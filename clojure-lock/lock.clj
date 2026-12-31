;; SPDX-FileCopyrightText: The ci Authors
;; SPDX-License-Identifier: 0BSD

;; Checks the dependency stores of a Clojure build against a committed lock.
;;
;;   bb --config <dir>/bb.edn <dir>/lock.clj COMMAND [OPTIONS]
;;
;;   tools     download the deps.clj tools without running them, then check them
;;   verify    check every jar, git checkout and tools file
;;   generate  build the lock from a resolve that starts with empty stores
;;   prepare   print the commands the lock was generated from
;;
;; Exit codes: 0 when everything matches, 1 on a mismatch, a file the lock does
;; not list, a Maven repository the project does not use or a failed resolve, 2 on
;; a usage error or an unreadable file.
;;
;; The stores are untrusted input. Nothing in them is loaded or run here, and
;; what git answers about a checkout counts only after its bytes were hashed.
;;
;; The verdicts of a version 2 lock are claims of whoever wrote the lock. Their
;; form is checked and the weak ones are listed; whether they are true is not.
(ns lock
  (:require [babashka.fs :as fs]
            [babashka.process :as process]
            [clojure.edn :as edn]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [edamame.core :as edamame])
  (:import (java.io ByteArrayOutputStream)
           (java.nio.file Files LinkOption)
           (java.security MessageDigest)))

(def usage
  "usage: lock.clj tools|verify|generate|prepare [options]
  --lock FILE      the lock, deps-lock.edn by default
  --m2 DIR         the Maven repository
  --gitlibs DIR    the tools.gitlibs directory
  --tools DIR      the deps.clj tools directory
generate only:
  --prepare CMD    a command that resolves what a build needs; repeatable,
                   the commands of the existing lock by default
  --prune          drop entries this resolve did not produce
  --version N      the format to write, 1 or 2; that of the existing lock by
                   default, 1 without one
  --bb FILE        the babashka to resolve with, the running one by default")

(defn fail
  "Ends the run with an exit code and a message."
  [code message]
  (throw (ex-info message {::exit code})))

;; ---------------------------------------------------------------- hashing

(defn hex [^bytes digest]
  (apply str (map #(format "%02x" (bit-and % 0xff)) digest)))

(defn sha256-file [file]
  (let [digest (MessageDigest/getInstance "SHA-256")
        buffer (byte-array 65536)]
    (with-open [in (io/input-stream (fs/file file))]
      (loop []
        (let [n (.read in buffer)]
          (when (pos? n)
            (.update digest buffer 0 n)
            (recur)))))
    (hex (.digest digest))))

(defn git-object-id
  "The SHA-1 id git gives an object of this type and content, as bytes."
  ^bytes [type ^bytes content]
  (let [digest (MessageDigest/getInstance "SHA-1")]
    (.update digest (.getBytes (str type " " (alength content) "\0") "UTF-8"))
    (.update digest content)
    (.digest digest)))

;; ------------------------------------------------------------ git checkouts

(def no-follow (into-array LinkOption [LinkOption/NOFOLLOW_LINKS]))

(defn real-directory? [path]
  (Files/isDirectory (fs/path path) no-follow))

(defn real-file? [path]
  (Files/isRegularFile (fs/path path) no-follow))

(defn children [dir]
  (sort-by str (fs/list-dir dir)))

(declare tree-id)

(defn tree-entry
  "The git tree entry of a file, link or directory. nil for a directory
  without files, which git does not record."
  [path]
  (let [file-name (fs/file-name path)]
    (cond
      ;; A nested .git is a submodule or a planted repository. git would
      ;; leave it out of the tree, so it must not go unnoticed.
      (.equalsIgnoreCase ".git" file-name)
      (throw (ex-info (str "nested .git at " path) {::unsupported true}))

      (fs/sym-link? path)
      {:mode "120000" :name file-name :sort file-name
       :id (git-object-id "blob" (.getBytes (str (fs/read-link path)) "UTF-8"))}

      (real-directory? path)
      (when-let [id (tree-id (children path))]
        {:mode "40000" :name file-name :sort (str file-name "/") :id id})

      (real-file? path)
      {:mode (if (contains? (set (map str (fs/posix-file-permissions path))) "OWNER_EXECUTE")
               "100755"
               "100644")
       :name file-name :sort file-name
       :id (git-object-id "blob" (fs/read-all-bytes path))}

      :else
      (throw (ex-info (str "neither file, link nor directory: " path) {::unsupported true})))))

(defn tree-id
  "The git tree id of these paths as bytes, computed from the files alone.
  git's index and exclude files live inside the store and may hide a file."
  ^bytes [paths]
  (when-let [entries (seq (keep tree-entry paths))]
    (let [out (ByteArrayOutputStream.)]
      (doseq [{:keys [mode name id]}
;; git compares the names as unsigned bytes, the order of their hex.
              (sort-by #(hex (.getBytes ^String (:sort %) "UTF-8")) entries)]
        (.write out (.getBytes (str mode " " name "\0") "UTF-8"))
        (.write out ^bytes id))
      (git-object-id "tree" (.toByteArray out)))))

(defn checkout-tree
  "The tree id of a checkout's files, all but the .git link at its root."
  [checkout]
  (some-> (tree-id (remove #(and (= ".git" (fs/file-name %)) (real-file? %))
                           (children checkout)))
          hex))

(defn commit-bytes
  "The raw bytes of a commit, nil when the repository lacks it."
  [checkout sha]
  ;; GIT_DIR and its relatives would point git at another repository, and a
  ;; replace ref would answer with another object. A repository that calls
  ;; itself a partial clone makes git fetch a missing commit, with a command
  ;; its own config names.
  (let [env (-> (into {} (remove #(str/starts-with? (key %) "GIT_")) (System/getenv))
                (assoc "GIT_NO_REPLACE_OBJECTS" "1" "GIT_NO_LAZY_FETCH" "1"))
        {:keys [exit out]} @(process/process
                             ["git" "-C" (str checkout) "cat-file" "commit" sha]
                             {:out :bytes :err :string :env env})]
    (when (zero? exit) out)))

(defn inspect-checkout
  "What a checkout holds: {:tree id} when its commit and its files agree with
  the revision its directory is named after, else {:problem k :detail m}."
  [checkout sha]
  (if-let [commit (commit-bytes checkout sha)]
    (let [found (hex (git-object-id "commit" commit))
          tree (second (re-find #"\Atree ([0-9a-f]{40})\n" (String. ^bytes commit "UTF-8")))]
      (if (not= found sha)
        {:problem :commit-mismatch :detail {:found found}}
        (try
          (let [files (checkout-tree checkout)]
            (if (= files tree)
              {:tree tree}
              {:problem :tree-mismatch :detail {:commit tree :files files}}))
          (catch clojure.lang.ExceptionInfo e
            (if (::unsupported (ex-data e))
              {:problem :tree-mismatch :detail {:commit tree :files (ex-message e)}}
              (throw e))))))
    {:problem :missing-commit :detail {}}))

;; ------------------------------------------------------------- the stores

(defn relative [root file]
  (str/join "/" (map str (fs/components (fs/relativize root file)))))

(defn files-below
  "Every regular file below a directory, through links."
  [dir]
  (if (fs/directory? dir)
    (filter fs/regular-file? (map fs/path (file-seq (fs/file dir))))
    []))

(defn scan-mvn [dir]
  (into (sorted-map)
        (for [file (files-below dir)
              :when (str/ends-with? (fs/file-name file) ".jar")]
          [(relative dir file) (sha256-file file)])))

(defn scan-git
  "The checkouts below libs/<group>/<name>/<sha>, each as inspect-checkout
  describes it. Anything else found on the way is a :stray."
  [gitlibs]
  (let [libs (fs/path gitlibs "libs")
        level (fn [paths]
                (mapcat #(if (real-directory? %) (children %) [%]) paths))]
    (into (sorted-map)
          (when (fs/directory? libs)
            (for [path (level (level (children libs)))
                  :let [k (relative libs path)
                        sha (fs/file-name path)]]
              [k (if (and (= 3 (count (str/split k #"/")))
                          (real-directory? path)
                          (re-matches #"[0-9a-f]{40}" sha))
                   (inspect-checkout path sha)
                   {:problem :stray})])))))

(defn tools-version [file-name]
  (second (re-matches #"clojure-tools-([0-9].*)\.jar" file-name)))

(defn scan-tools
  "The files of the deps.clj tools under <version>/ClojureTools/<file>. The
  default directory has that layout; DEPS_CLJ_TOOLS_DIR names a directory that
  holds the files themselves, where the tools jar tells the version."
  [dir]
  (let [versions (when (fs/directory? dir)
                   (keep #(tools-version (fs/file-name %)) (children dir)))]
    (if (next versions)
      {:problem {:ambiguous (vec (sort versions))}}
      {:files (into (sorted-map)
                    (for [file (files-below dir)]
                      [(str (when (seq versions) (str (first versions) "/ClojureTools/"))
                            (relative dir file))
                       (sha256-file file)]))})))

(defn tools-jar? [k]
  (some? (re-matches #"[^/]+/ClojureTools/clojure-tools-[0-9][^/]*\.jar" k)))

(defn refuse-redirect
  "Ends the run when the project sends its jars to a Maven repository of its
  own, since the one checked here would not be the one the build uses. bb.edn
  may hold code in its tasks, which edamame reads and nothing evaluates."
  []
  (doseq [file ["deps.edn" "bb.edn"]
          :when (fs/exists? file)]
    (let [config (try (edamame/parse-string (slurp (fs/file file)) {:all true})
                      (catch Exception e
                        (fail 2 (str file " is not readable: " (ex-message e)))))]
      (when-not (map? config)
        (fail 2 (str file " is not a map")))
      (when (contains? config :mvn/local-repo)
        (fail 1 (str file " sets :mvn/local-repo, so its jars would go unchecked; remove the key"))))))

;; --------------------------------------------------------------- the lock

(defn digest-map? [m]
  (and (map? m)
       (every? string? (keys m))
       (every? #(and (string? %) (re-matches #"[0-9a-f]{64}" %)) (vals m))))

(def verdicts
  "What an entry of :mvn may say about its jar, strongest first, with the keys
  each verdict takes besides :sha256 and :verdict."
  [[:pgp {:required [:signer] :optional [:key]}]
   [:source-match {:required [:repo :tag :tag-commit] :optional [:rebuild]}]
   [:ancestor-match {:required [:repo :tag :tag-commit :commit :distance] :optional [:rebuild]}]
   [:commit-match {:required [:repo :branch :commit] :optional [:rebuild]}]
   [:reviewed-exception {:required [:reason]}]
   [:unexamined {}]])

(def strong-verdicts #{:pgp :source-match})

(def entry-keys
  "The order an entry is written in."
  [:sha256 :verdict :signer :key :repo :tag :tag-commit :branch :commit :distance :rebuild :reason])

(def rebuild-keys [:classes :command :classpath :jdk :clojure :gensym-skip])

(defn matches? [pattern]
  #(and (string? %) (some? (re-matches pattern %))))

(def text?
  "One line that shows a reader what it holds: \\p{C} has the control characters
  and the bidirectional overrides, Zl and Zp the other line separators. A GitHub
  runner takes ##[ anywhere in a line for a command and may not print the line."
  (every-pred (matches? #"[^\p{C}\p{Zl}\p{Zp}]+")
              (complement str/blank?)
              #(not (str/includes? % "##["))))

(def commit? (matches? #"[0-9a-f]{40}"))

(def ref-name?
  "A name that the git a reader passes it to takes for nothing else: a leading -
  is an option, a leading + or a : a refspec, .. a range, and the rest patterns
  or revisions."
  (every-pred (matches? #"[^\s\p{Z}\p{C}:?*\[^~\\]+")
              #(not (re-find #"^[-+]|\.\.|@\{" %))))

(defn repo-url?
  "An https URL in the one spelling that lets two entries be compared."
  [v]
  (and ((matches? #"https://[a-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~-]+)+") v)
       (not (str/ends-with? v ".git"))
       (not-any? #{"." ".."} (str/split v #"/"))))

(defn key-problem
  "Why a map lacks a required key or has one it does not take, or nil."
  [m required optional]
  (let [missing (remove #(contains? m %) required)
        extra (remove (set (concat required optional)) (keys m))]
    (cond
      (seq missing) (str "lacks " (str/join ", " (map pr-str missing)))
      (seq extra) (str "does not take " (str/join ", " (map pr-str extra))))))

(defn rebuild-problem
  "Why a value is no recipe for rebuilding the classes of a jar, or nil."
  [rebuild]
  ;; Destructuring turns a list into a map, so map? has to see the value first.
  (if-not (map? rebuild)
    "is not a map"
    (let [{:keys [classes command classpath jdk clojure gensym-skip]} rebuild]
      (or
        (key-problem rebuild [:classes :command :classpath :jdk] [:clojure :gensym-skip])
        (cond
          (not (pos-int? classes)) "needs a positive number as :classes"
          (not (text? command)) "needs one line of text as :command"
          (not (and (digest-map? classpath) (every? text? (keys classpath))))
          "needs a map of paths to SHA-256 digests as :classpath"
          (not (and (map? jdk) (= #{:major :vendor} (set (keys jdk)))
                    (pos-int? (:major jdk)) (text? (:vendor jdk))))
          "needs {:major number, :vendor text} as :jdk"
          (and (contains? rebuild :clojure) (not (ref-name? clojure)))
          "needs a version as :clojure"
          (and (contains? rebuild :gensym-skip) (not (contains? rebuild :clojure)))
          "takes :gensym-skip only with :clojure"
          (and (contains? rebuild :gensym-skip) (not (nat-int? gensym-skip)))
          "needs a number of at least 0 as :gensym-skip")))))

(def fields
  "What each key of an entry holds: a predicate and its description."
  {:sha256 [(matches? #"[0-9a-f]{64}") "a SHA-256 digest"]
   :signer [(matches? #"[0-9A-F]{40}|[0-9A-F]{64}")
            "the whole fingerprint of a primary key, 40 or 64 upper-case hex digits"]
   :key [#{:expired} ":expired, the only state of a key an entry may note"]
   :repo [repo-url? "an https URL without user name, query, trailing slash or .git"]
   :tag [ref-name? "a tag name"]
   :tag-commit [commit? "a whole commit id"]
   :branch [ref-name? "a branch name"]
   :commit [commit? "a whole commit id"]
   :distance [pos-int? "a number of commits, at least 1"]
   :reason [#(and (text? %) (<= 20 (count (str/trim %)))) "one line of at least 20 characters"]})

(defn entry-problem
  "Why a value is no entry of a version 2 :mvn, or nil."
  [entry]
  (let [verdict (when (map? entry) (:verdict entry))
        {:keys [required optional] :as known} (get (into {} verdicts) verdict)]
    (cond
      (not (map? entry)) "is not a map with :sha256 and :verdict"
      (not (contains? entry :verdict)) "has no :verdict"
      (= :javap-equivalent verdict)
      "has the :verdict :javap-equivalent, which is no verdict; state it in the :reason of a :reviewed-exception"
      (nil? known) (str "has the unknown :verdict " (pr-str verdict))
      :else
      (or (key-problem entry (concat [:sha256 :verdict] required) optional)
          (some (fn [[k v]]
                  (when-let [[valid? wanted] (fields k)]
                    (when-not (valid? v)
                      (str "has " (pr-str v) " as " k ", not " wanted))))
                entry)
          (when (contains? entry :rebuild)
            (some->> (rebuild-problem (:rebuild entry)) (str "has a :rebuild that ")))))))

(defn mvn-problem
  "Why a value is no :mvn of a version 2 lock, or nil."
  [mvn]
  (if-not (map? mvn)
    ":mvn is not a map"
    (some (fn [[path entry]]
            (if (text? path)
              (some->> (entry-problem entry) (str ":mvn " (pr-str path) " "))
              (str ":mvn has " (pr-str path) " as a path, not one line of text")))
          mvn)))

(defn mvn-digests
  "The digests of :mvn by path, for either version of the lock."
  [mvn]
  (update-vals mvn #(if (map? %) (:sha256 %) %)))

(defn lock-problem
  "Why a value is no lock, or nil."
  [lock]
  (let [{:keys [version prepare tools mvn git]} (when (map? lock) lock)]
    (cond
      (not (map? lock)) "it is not a map"
      (not (contains? #{1 2} version))
      (str "its :version is " (pr-str version) ", this checker reads 1 and 2")
      (not= #{:version :prepare :tools :mvn :git} (set (keys lock)))
      "its keys are not :version, :prepare, :tools, :mvn and :git"
      (not (and (vector? prepare)
                (every? #(and (string? %) (not (str/blank? %)) (not (re-find #"[\r\n]" %))) prepare)))
      ":prepare is not a vector of one-line commands"
      (not (digest-map? tools)) ":tools does not map paths to SHA-256 digests"
      (and (= 1 version) (not (digest-map? mvn))) ":mvn does not map paths to SHA-256 digests"
      (not (and (map? git)
                (every? string? (keys git))
                (every? #(and (map? %) (= [:tree] (keys %)) (string? (:tree %))
                              (re-matches #"[0-9a-f]{40}" (:tree %)))
                        (vals git))))
      ":git does not map checkouts to {:tree id}"
      (= 2 version) (mvn-problem mvn))))

(defn read-lock [file]
  (when-not (fs/regular-file? file)
    (fail 2 (str "no lock at " file)))
  (let [lock (try (edn/read-string (slurp (fs/file file)))
                  (catch Exception e
                    (fail 2 (str file " is not readable EDN: " (ex-message e)))))]
    (when-let [problem (lock-problem lock)]
      (fail 2 (str file " is not a lock: " problem)))
    lock))

(defn header
  "The comment and blank lines a lock starts with, where its license is."
  [file]
  (if (fs/regular-file? file)
    (->> (str/split-lines (slurp (fs/file file)))
         (take-while #(or (str/blank? %) (str/starts-with? % ";")))
         (map #(str % "\n"))
         str/join)
    ""))

(defn render-map
  "A map on one line with its keys in this order. render-value turns a key and
  its value into the text of the value."
  [order render-value m]
  (str "{" (str/join ", " (for [k order :when (contains? m k)]
                            (str (pr-str k) " " (render-value k (get m k)))))
       "}"))

(defn render-entry
  "An entry of :mvn as text, the same for equal entries: a digest in version 1,
  a map in version 2."
  [entry]
  (if (map? entry)
    (render-map entry-keys
                (fn [k v]
                  (if (= :rebuild k)
                    (render-map rebuild-keys
                                (fn [k v]
                                  (case k
                                    :classpath (pr-str (into (sorted-map) v))
                                    :jdk (render-map [:major :vendor] #(pr-str %2) v)
                                    (pr-str v)))
                                v)
                    (pr-str v)))
                entry)
    (pr-str entry)))

(defn render
  "The lock as text: sorted, one entry per line, so a diff names what changed."
  [{:keys [version prepare tools mvn git]}]
  (let [block (fn [open lines close indent]
                (str open (str/join (str "\n" (apply str (repeat indent " "))) lines) close))
        entries (fn [m render-value]
                  (for [[k v] (into (sorted-map) m)] (str (pr-str k) " " (render-value v))))]
    (str "{:version " version "\n"
         " :prepare " (block "[" (map pr-str prepare) "]" 11) "\n"
         " :tools " (block "{" (entries tools pr-str) "}" 9) "\n"
         " :mvn " (block "{" (entries mvn render-entry) "}" 7) "\n"
         " :git " (block "{" (entries git pr-str) "}" 7) "}\n")))

;; ------------------------------------------------------------- comparison

(defn diff-digests [locked found]
  (let [unlisted (into (sorted-map) (remove #(contains? locked (key %))) found)
        changed (into (sorted-map)
                      (for [[k digest] found
                            :let [expected (get locked k)]
                            :when (and expected (not= expected digest))]
                        [k {:locked expected :found digest}]))]
    (cond-> {}
      (seq unlisted) (assoc :unlisted unlisted)
      (seq changed) (assoc :changed changed))))

(defn diff-git [locked found]
  (reduce-kv
   (fn [diff k {:keys [problem detail tree]}]
     (let [expected (:tree (get locked k))]
       (cond
         (= :stray problem) (assoc-in diff [:unlisted k] {})
         problem (assoc-in diff [problem k] detail)
         (nil? expected) (assoc-in diff [:unlisted k] {:tree tree})
         (not= expected tree) (assoc-in diff [:tree-mismatch k] {:locked expected :files tree})
         :else diff)))
   (sorted-map)
   found))

(defn diff-tools [locked {:keys [problem files]}]
  (or problem (diff-digests locked files)))

(defn without-empty [m]
  (into {} (filter (comp seq val)) m))

(defn render-diff [diff]
  (str/join
   (for [[store kinds] (sort diff)
         [kind entries] (sort kinds)]
     (str (pr-str store) " " (pr-str kind) "\n"
          (str/join (for [entry entries]
                      (str "  " (if (map-entry? entry)
                                  (str (pr-str (key entry)) " " (pr-str (val entry)))
                                  (pr-str entry))
                           "\n")))))))

(defn report
  "Prints a diff and returns the exit code it stands for."
  [title diff]
  (if (empty? diff)
    0
    (let [text (render-diff diff)]
      (println (str "::error::" title))
      (print text)
      (when-let [summary (not-empty (System/getenv "GITHUB_STEP_SUMMARY"))]
        (spit summary (str "### " title "\n\n```clojure\n" text "```\n") :append true))
      1)))

(defn render-claims
  "The verdicts of a version 2 lock as text: how many of each, and every weak
  entry. An entry stands behind two spaces and a quote, with its line breaks
  escaped, so nothing in it starts a :: command or ends a code block. text? and
  ref-name? keep out ##[, which starts a command anywhere in a line."
  [lock mvn]
  (let [counts (frequencies (map :verdict (vals mvn)))
        expired (count (filter :key (vals mvn)))
        weak (remove #(strong-verdicts (:verdict (val %))) (into (sorted-map) mvn))]
    (str "Claimed verdicts of " (count mvn) " Maven jars in " lock ", which nothing here checks:\n"
         "  " (str/join ", " (for [[verdict] verdicts
                                    :let [n (counts verdict)]
                                    :when n]
                                (str verdict " " n
                                     (when (and (= :pgp verdict) (pos? expired))
                                       (str " (" expired " with an expired key)")))))
         "\n"
         (when (seq weak)
           (str "Weak entries, which need the maintainer:\n"
                (str/join (for [[path entry] weak]
                            (str "  " (pr-str path) " " (render-entry entry) "\n"))))))))

(defn report-claims
  "Prints what a version 2 lock claims about its jars. It decides nothing."
  [lock {:keys [version mvn]}]
  (when (and (= 2 version) (seq mvn))
    (let [text (render-claims lock mvn)]
      (print text)
      (when-let [summary (not-empty (System/getenv "GITHUB_STEP_SUMMARY"))]
        (spit summary (str "### Claimed verdicts\n\n```text\n" text "```\n") :append true)))))

;; --------------------------------------------------------------- commands

(defn running-bb []
  (-> (java.lang.ProcessHandle/current) .info .command (.orElse nil)
      (or (some-> (fs/which "bb") str)
          (fail 2 "cannot tell which bb is running"))))

(defn fetch-tools!
  "Makes deps.clj download its tools. It does so right before it starts java
  for -X, and JAVA_CMD=false leaves nothing to start, so no downloaded code
  runs. -Scp skips the classpath, which would resolve Clojure's own jar."
  [bb env]
  (fs/with-temp-dir [scratch {}]
    (let [{:keys [out]} @(process/process
                          [bb "clojure" "-Scp" "." "-X" "clojure.core/identity"]
                          {:dir (str scratch) :out :string :err :out
                           :extra-env (assoc env "JAVA_CMD" "false")})]
      out)))

(defn require-tools-jar [{:keys [files problem]} output]
  (when-not (or problem (some tools-jar? (keys files)))
    (print output)
    (fail 1 "deps.clj did not download its tools")))

(defn tools-command [{:keys [lock tools given]}]
  (let [locked (:tools (read-lock lock))
        output (fetch-tools! (running-bb)
                             (if (:tools given)
                               {"DEPS_CLJ_TOOLS_DIR" (str (fs/absolutize tools))}
                               {}))
        found (scan-tools tools)]
    (require-tools-jar found output)
    (let [code (report (str "The deps.clj tools do not match " lock)
                       (without-empty {:tools (diff-tools locked found)}))]
      (when (zero? code)
        (println (count (:files found)) "deps.clj tools files match" lock))
      code)))

(defn verify-command [{:keys [lock m2 gitlibs tools]}]
  (refuse-redirect)
  (let [locked (read-lock lock)
        mvn (scan-mvn m2)
        git (scan-git gitlibs)
        found-tools (scan-tools tools)
        code (report (str "The dependencies do not match " lock)
                     (without-empty {:mvn (if (and (empty? mvn) (seq (:mvn locked)))
                                             ;; The build resolved somewhere else.
                                             {:empty [m2]}
                                             (diff-digests (mvn-digests (:mvn locked)) mvn))
                                     :git (diff-git (:git locked) git)
                                     :tools (diff-tools (:tools locked) found-tools)}))]
    (report-claims lock locked)
    (when (zero? code)
      (println (count mvn) "jars," (count git) "git checkouts and"
               (count (:files found-tools)) "deps.clj tools files match" lock)
      ;; A lock may list more than one build needs, so these can be right.
      (doseq [[store dir found] [[:git gitlibs git] [:tools tools (:files found-tools)]]
              :when (and (empty? found) (seq (store locked)))]
        (println (str "::notice::" dir " is empty, although " lock " lists " store " entries"))))
    code))

(defn prepare-command [{:keys [lock]}]
  (run! println (:prepare (read-lock lock)))
  0)

(defn write-script [file & lines]
  (spit (fs/file file) (str (str/join "\n" (cons "#!/bin/sh" lines)) "\n"))
  (fs/set-posix-file-permissions file "rwxr-xr-x"))

(defn sh-quote [s]
  (str "'" (str/replace (str s) "'" "'\\''") "'"))

(defn isolation
  "Prepares empty stores below a scratch directory and returns the environment
  that makes every resolve use them. HOME stays, because the clojure command
  breto puts on PATH finds its registries there. Native bb takes ~/.m2 from
  user.home whatever HOME says, hence the shim; clojure needs one as well,
  because it loads the project's bb.edn through a bb of its own."
  [scratch bb]
  (let [home (fs/path scratch "home")
        config (fs/path scratch "cfg")
        bin (fs/path scratch "bin")]
    (run! fs/create-dirs [home config bin])
    (spit (fs/file config "deps.edn")
          (str "{:mvn/local-repo " (pr-str (str (fs/path home ".m2" "repository"))) "}\n"))
    (write-script (fs/path bin "bb")
                  (str "exec " (sh-quote bb) " " (sh-quote (str "-Duser.home=" home)) " \"$@\""))
    (write-script (fs/path bin "clojure")
                  (str "exec " (sh-quote (fs/path bin "bb")) " clojure \"$@\""))
    {"CLJ_CONFIG" (str config)
     "GITLIBS" (str (fs/path scratch "gitlibs"))
     "DEPS_CLJ_TOOLS_DIR" (str (fs/path scratch "tools"))
     "PATH" (str bin ":" (System/getenv "PATH"))}))

(defn merge-entries [old new prune]
  (if prune new (merge old new)))

(defn merge-mvn
  "The :mvn of a version 2 lock. A path the old lock has keeps its entry, whose
  digest is the one found; whatever has no verdict is :unexamined."
  [old digests prune]
  (let [unexamined (fn [digest] {:sha256 digest :verdict :unexamined})
        entries (update-vals old #(if (map? %) % (unexamined %)))]
    (merge-entries entries
                   (into {} (for [[path digest] digests]
                              [path (get entries path (unexamined digest))]))
                   prune)))

(defn generate-command [{:keys [lock prepare prune bb version]}]
  (let [existing (when (fs/exists? lock) (read-lock lock))
        version (or version (:version existing) 1)
        commands (vec (or (seq prepare) (:prepare existing)))]
    (when (< version (:version existing 1))
      (fail 2 (str lock " has version " (:version existing) ", and version " version
                   " would drop its verdicts")))
    (when (empty? commands)
      (fail 2 "generate needs --prepare, since no existing lock names the commands"))
    (when-let [command (first (filter #(re-find #"[\r\n]" %) commands))]
      (fail 2 (str "a --prepare command is one line, not " (pr-str command))))
    (refuse-redirect)
    (fs/with-temp-dir [temp {}]
      (let [scratch (fs/canonicalize temp)
            env (isolation scratch (or bb (running-bb)))
            output (fetch-tools! (str (fs/path scratch "bin" "bb")) env)
            _ (require-tools-jar (scan-tools (get env "DEPS_CLJ_TOOLS_DIR")) output)
            _ (doseq [command commands]
                (println "+" command)
                (let [{:keys [exit]} @(process/process ["sh" "-c" command]
                                                       {:out :inherit :err :inherit :extra-env env})]
                  (when-not (zero? exit)
                    (fail 1 (str "'" command "' failed with status " exit)))))
            mvn (scan-mvn (fs/path scratch "home" ".m2" "repository"))
            git (scan-git (get env "GITLIBS"))
            tools (scan-tools (get env "DEPS_CLJ_TOOLS_DIR"))
            _ (when (empty? mvn)
                (fail 1 "the prepare commands resolved no jar into the empty Maven repository"))
            ;; A new entry is what generate is for. Everything else, a changed
            ;; digest above all, is what the lock exists to catch.
            refused (without-empty
                     {:mvn (dissoc (diff-digests (mvn-digests (:mvn existing)) mvn) :unlisted)
                      :git (let [diff (diff-git (:git existing) git)
                                 strays (into {} (filter (comp empty? val)) (:unlisted diff))]
                             (cond-> (dissoc diff :unlisted)
                               (seq strays) (assoc :unlisted strays)))
                      :tools (dissoc (diff-tools (:tools existing) tools) :unlisted)})
            code (report (str "Refusing to change what " lock " pins") refused)]
        (when (zero? code)
          (spit (fs/file lock)
                (str (header lock)
                     (render {:version version
                              :prepare commands
                              :tools (merge-entries (:tools existing) (:files tools) prune)
                              :mvn ((if (= 2 version) merge-mvn merge-entries) (:mvn existing) mvn prune)
                              :git (merge-entries (:git existing)
                                                  (update-vals git #(select-keys % [:tree]))
                                                  prune)})))
          (println "wrote" lock))
        code))))

;; ----------------------------------------------------------- command line

(defn default-options []
  (let [user-home (System/getProperty "user.home")]
    {:lock "deps-lock.edn"
     :m2 (str (fs/path user-home ".m2" "repository"))
     :gitlibs (or (not-empty (System/getenv "GITLIBS"))
                  (str (fs/path user-home ".gitlibs")))
     ;; deps.clj looks below HOME, native bb's Maven resolver below user.home.
     :tools (or (not-empty (System/getenv "DEPS_CLJ_TOOLS_DIR"))
                (str (fs/path (or (System/getenv "HOME") user-home) ".deps.clj")))}))

(def store-options #{"--m2" "--gitlibs" "--tools"})

(def command-options
  {"tools" #{"--lock" "--tools"}
   "verify" (conj store-options "--lock")
   "generate" #{"--lock" "--prepare" "--prune" "--version" "--bb"}
   "prepare" #{"--lock"}})

(defn parse-options [command args]
  (loop [options (default-options) [option value & more :as args] args]
    (cond
      (empty? args) options
      (not (contains? (command-options command) option))
      (fail 2 (str command " does not take " option "\n" usage))
      (= "--prune" option) (recur (assoc options :prune true) (rest args))
      (str/blank? value) (fail 2 (str option " needs a value\n" usage))
      (= "--version" option)
      (if (contains? #{"1" "2"} value)
        (recur (assoc options :version (parse-long value)) more)
        (fail 2 (str "--version is 1 or 2, not " (pr-str value) "\n" usage)))
      (= "--prepare" option) (recur (update options :prepare (fnil conj []) value) more)
      :else (let [k (keyword (subs option 2))]
              (recur (-> options (assoc k value) (assoc-in [:given k] true)) more)))))

(defn main [[command & args]]
  (let [run (case command
              "tools" tools-command
              "verify" verify-command
              "generate" generate-command
              "prepare" prepare-command
              (fail 2 usage))]
    (run (parse-options command args))))

(let [code (try
             (main *command-line-args*)
             (catch clojure.lang.ExceptionInfo e
               (if-let [code (::exit (ex-data e))]
                 (do (binding [*out* *err*] (println (str "::error::" (ex-message e))))
                     code)
                 (throw e))))]
  (flush)
  (System/exit code))
