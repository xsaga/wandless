;;; wandless.el --- Pure Emacs Lisp spell checker; no external magic, spells, enchantments, etc. needed  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "27.1"))
;; Keywords: wp, convenience

;;; Commentary:

;; A spell checker written in Emacs Lisp that reads Hunspell dictionaries
;; (the .aff/.dic files shipped with LibreOffice) and plugs into the stock
;; `ispell' and `flyspell' packages.  No aspell, hunspell or other external
;; program is needed, which makes it handy on MS-Windows.
;;
;; Setup:
;;
;;   (require 'wandless)
;;   (wandless-mode 1)
;;   ;; once: M-x wandless-download-dictionaries  (en_US and es_ES)
;;
;; Then use M-x ispell, M-$, flyspell-mode, M-x ispell-change-dictionary
;; as usual.  Dictionary names are the file names ("en_US", "es_ES"), plus
;; aliases ("english", "castellano"...) and combinations such as
;; "es_ES,en_US" (a word is correct if any of the dictionaries accepts it).
;;
;; How it hooks in: ispell.el talks to a subprocess using the "ispell -a"
;; pipe protocol, and flyspell calls process primitives on `ispell-process'
;; directly, so a real process object is required.  `wandless-mode' gives
;; ispell a loopback TCP connection to Emacs itself (127.0.0.1, ephemeral
;; port, the listening socket is closed right after connecting).  Lines
;; that ispell sends are answered in Lisp and the answer is written back
;; through the socket, so ispell and flyspell run unmodified.
;;
;; Supported Hunspell features: FLAG (char/UTF-8/long/num), AF aliases,
;; PFX/SFX with conditions, cross products and two-level suffixes
;; (continuation classes), NEEDAFFIX/PSEUDOROOT, ONLYINCOMPOUND,
;; FORBIDDENWORD, NOSUGGEST, TRY, REP, MAP, ICONV.  Not supported:
;; compounding, phonetic suggestions, morphology.
;;
;; Suggestions: candidates come from REP/MAP tables, sound-alike letters
;; (`wandless-confusions', e.g. b/v, ll/y in Spanish), single edits,
;; run-together words and, when those find little, inflected forms of
;; nearby roots.  They are ranked by a weighted edit distance in which
;; accents, doubled letters, silent h, sound-alike letters, neighbouring
;; keys and swapped letters are cheap mistakes.

;;; Code:

(require 'cl-lib)
(require 'ispell)

(defconst wandless-version "0.1")

(defvar wandless-mode)

(defgroup wandless nil
  "Pure Emacs Lisp spell checker; no external magic, spells, enchantments, etc. needed."
  :group 'ispell
  :prefix "wandless-")

(defcustom wandless-directory (locate-user-emacs-file "wandless/")
  "Directory holding NAME.aff and NAME.dic Hunspell dictionary files.
Personal dictionaries are saved here too, unless
`ispell-personal-dictionary' says otherwise."
  :type 'directory)

(defcustom wandless-default-dictionary "en_US"
  "Dictionary used when `ispell-dictionary' is nil."
  :type 'string)

(defcustom wandless-dictionary-aliases
  '(("english" . "en_US") ("american" . "en_US") ("british" . "en_GB")
    ("castellano" . "es_ES") ("castellano8" . "es_ES") ("spanish" . "es_ES")
    ("espanol" . "es_ES") ("español" . "es_ES"))
  "Alist mapping ispell-style dictionary names to dictionary file names."
  :type '(alist :key-type string :value-type string))

(defcustom wandless-combined-dictionaries '("es_ES,en_US" "en_US,es_ES")
  "Combined dictionaries offered by `ispell-change-dictionary'.
A word is correct if any member accepts it.  Suggestions from the
first member come first.  Entries whose files are missing are hidden."
  :type '(repeat string))

(defcustom wandless-max-suggestions 12
  "Maximum number of suggestions returned for a misspelled word."
  :type 'integer)

(defcustom wandless-min-word-length 2
  "Words shorter than this are not checked.
The default skips single letters (key names such as C-x), like aspell."
  :type 'integer)

(defcustom wandless-confusions
  '(("es" ("b" . "v") ("v" . "b") ("ll" . "y") ("y" . "ll") ("g" . "j")
     ("j" . "g") ("c" . "z") ("z" . "c") ("s" . "z") ("z" . "s") ("c" . "s")
     ("s" . "c") ("x" . "s") ("s" . "x") ("qu" . "k") ("k" . "qu")))
  "Sound-alike substitutions tried when suggesting, by language.
Each entry is (LANG-PREFIX (FROM . TO)...); it applies to dictionaries
whose name starts with LANG-PREFIX.  Up to two substitutions are
combined, so \"balla\" can become \"vaya\"."
  :type '(alist :key-type string :value-type (alist :key-type string :value-type string)))

(defcustom wandless-split-words
  '(("es" "a" "al" "de" "del" "el" "en" "la" "lo" "las" "los" "le" "se" "si"
     "un" "una" "y" "o" "que" "por" "con" "sin" "mi" "tu" "su" "no" "ya")
    ("en" "a" "an" "as" "at" "by" "in" "is" "it" "of" "on" "or" "to" "the"))
  "Short words that are often run into the next one, by language.
\"encuenta\" -> \"en cuenta\" is suggested early because \"en\" is listed."
  :type '(alist :key-type string :value-type (repeat string)))

(defcustom wandless-prohibited-words
  '(("es" "éso" "ésto" "aquéllo"))
  "Words always reported as errors although a dictionary accepts them, by language.
Each entry is (LANG-PREFIX WORD...); it applies to dictionaries whose
name starts with LANG-PREFIX.  Words in your personal dictionary win.

The default lists Spanish neuter demonstratives, which never take an
accent.  LanguageTool also flags the accented demonstratives and
\"sólo\" (ése, ésta, éstos, aquél, ...), following the 2010 RAE
recommendation; add them here if you want that stricter style:
  (push \"sólo\" (alist-get \"es\" wandless-prohibited-words nil nil #\='equal))"
  :type '(alist :key-type string :value-type (repeat string)))

(defcustom wandless-cheap-vowel-languages '("en")
  "Languages where writing the wrong vowel is a common mistake.
In these, a vowel replaced by another vowel ranks like a typo on a
neighbouring key."
  :type '(repeat string))

(defcustom wandless-download-base-url
  "https://raw.githubusercontent.com/LibreOffice/dictionaries/master/"
  "Base URL of the LibreOffice dictionaries repository."
  :type 'string)

(defcustom wandless-frequency-weight 0.8
  "How much word frequency counts when ranking suggestions.
Frequency only breaks near-ties: a candidate's cost (roughly, edits
needed) is reduced by up to this amount for the most common words, and
by nothing for words absent from the frequency list.  0 disables it.
Frequencies come from freq-LANG.txt in `wandless-directory', see
`wandless-download-frequencies'."
  :type 'number)

(defcustom wandless-frequency-base-url
  "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/"
  "Base URL of the FrequencyWords repository (word lists from OpenSubtitles)."
  :type 'string)

(defcustom wandless-frequency-alist
  '(("en" . "content/2018/en/en_50k.txt") ("es" . "content/2018/es/es_50k.txt"))
  "Frequency lists known to `wandless-download-frequencies', by language.
Each entry is (LANG . PATH), fetched from `wandless-frequency-base-url'
+ PATH and saved as freq-LANG.txt.  The format is one \"word count\"
per line, most frequent first."
  :type '(alist :key-type string :value-type string))

(defcustom wandless-download-alist
  '(("en_US" . "en/en_US") ("en_GB" . "en/en_GB") ("en_CA" . "en/en_CA")
    ("en_AU" . "en/en_AU") ("es_ES" . "es/es_ES") ("es_MX" . "es/es_MX")
    ("es_AR" . "es/es_AR"))
  "Dictionaries known to `wandless-download-dictionaries'.
Each entry is (NAME . PATH): NAME.aff and NAME.dic are fetched from
`wandless-download-base-url' + PATH + \".aff\"/\".dic\"."
  :type '(alist :key-type string :value-type string))

;;;; Dictionary data

(cl-defstruct (wandless--dict (:constructor wandless--make-dict) (:copier nil))
  name
  (words nil :documentation "Hash: root word -> list of flags, plus `root' if valid alone.")
  pfx sfx                  ; hash: affix string -> list of rules
  twofold                  ; hash: outer suffix flag -> (hash: affix -> inner rules)
  (max-pfx 0) (max-sfx 0)
  try rep map iconv
  needaffix forbidden nosuggest onlyincompound
  (flag-type 'char)
  af
  (bloom nil :documentation "Bool-vector Bloom filter of all word forms.")
  (index-cache nil :documentation "Suggestion index, see `wandless--dict-index'."))

;; A rule is a vector [FLAG STRIP AFFIX COND-RE COND-LEN CONT CROSS].

(defun wandless--coding-from-name (name)
  "Return the Emacs coding system for Hunspell SET value NAME."
  (if (null name)
      'utf-8
    (let* ((n (downcase name))
           (n (replace-regexp-in-string "\\`microsoft-" "" n))
           (n (replace-regexp-in-string "\\`iso8859-" "iso-8859-" n))
           (cs (intern n)))
      (if (coding-system-p cs) cs 'utf-8))))

(defun wandless--aff-coding (file)
  "Read the SET directive at the start of affix FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil 0 16384)
    (goto-char (point-min))
    (wandless--coding-from-name
     (and (re-search-forward "^SET[ \t]+\\([^ \t\r\n]+\\)" nil t)
          (match-string 1)))))

(defun wandless--parse-raw-flags (type s)
  "Parse flag string S according to flag TYPE into a list of integers."
  (pcase type
    ('long (let ((i 0) (n (length s)) r)
             (while (< (1+ i) n)
               (push (+ (* (aref s i) 65536) (aref s (1+ i))) r)
               (setq i (+ i 2)))
             (nreverse r)))
    ('num (mapcar #'string-to-number (split-string s "," t)))
    (_ (string-to-list s))))

(defun wandless--parse-flags (d s)
  "Parse flag string S of dictionary D, resolving AF aliases."
  (cond ((or (null s) (string-empty-p s)) nil)
        ((and (wandless--dict-af d) (string-match-p "\\`[0-9]+\\'" s))
         (let ((af (wandless--dict-af d)) (i (string-to-number s)))
           (and (< 0 i (length af)) (aref af i))))
        (t (wandless--parse-raw-flags (wandless--dict-flag-type d) s))))

(defun wandless--compile-cond (cond suffixp)
  "Compile Hunspell affix condition COND to (REGEXP . LENGTH).
SUFFIXP non-nil anchors at the end of the stem, else at the start."
  (if (or (null cond) (equal cond "."))
      (cons nil 0)
    (let ((i 0) (n (length cond)) parts)
      (while (< i n)
        (let ((c (aref cond i)))
          (cond ((eq c ?\[)
                 (let ((j (or (string-search "]" cond (1+ i)) (1- n))))
                   (push (substring cond i (1+ j)) parts)
                   (setq i (1+ j))))
                ((eq c ?.) (push "." parts) (setq i (1+ i)))
                (t (push (regexp-quote (string c)) parts) (setq i (1+ i))))))
      (setq parts (nreverse parts))
      (let ((re (apply #'concat parts)))
        (cons (if suffixp (concat re "\\'") (concat "\\`" re))
              (length parts))))))

(defun wandless--file-lines (file coding)
  (with-temp-buffer
    (let ((coding-system-for-read coding))
      (insert-file-contents file))
    (split-string (buffer-string) "\r?\n")))

(defun wandless--parse-map-entry (s)
  "Return the single characters of MAP entry S (parenthesized groups are dropped)."
  (let ((i 0) (n (length s)) chars)
    (while (< i n)
      (if (eq (aref s i) ?\()
          (setq i (1+ (or (string-search ")" s i) n)))
        (push (aref s i) chars)
        (setq i (1+ i))))
    (nreverse chars)))

(defun wandless--load-aff (d file coding)
  "Parse affix FILE (in CODING) into dictionary D."
  (let ((headers (make-hash-table :test 'equal))
        (sfx (make-hash-table :test 'equal))
        (pfx (make-hash-table :test 'equal))
        (max-s 0) (max-p 0) af-list af-started rep map iconv)
    (dolist (line (wandless--file-lines file coding))
      (let ((f (split-string line "[ \t]+" t)))
        (when (and f (not (string-prefix-p "#" (car f))))
          (pcase (car f)
            ("FLAG" (setf (wandless--dict-flag-type d)
                          (pcase (cadr f) ("long" 'long) ("num" 'num) (_ 'char))))
            ("AF" (if af-started
                      (push (wandless--parse-raw-flags
                             (wandless--dict-flag-type d) (or (cadr f) ""))
                            af-list)
                    (setq af-started t)))
            ("TRY" (setf (wandless--dict-try d) (cadr f)))
            ((or "NEEDAFFIX" "PSEUDOROOT")
             (setf (wandless--dict-needaffix d)
                   (car (wandless--parse-raw-flags (wandless--dict-flag-type d) (cadr f)))))
            ("FORBIDDENWORD"
             (setf (wandless--dict-forbidden d)
                   (car (wandless--parse-raw-flags (wandless--dict-flag-type d) (cadr f)))))
            ("NOSUGGEST"
             (setf (wandless--dict-nosuggest d)
                   (car (wandless--parse-raw-flags (wandless--dict-flag-type d) (cadr f)))))
            ("ONLYINCOMPOUND"
             (setf (wandless--dict-onlyincompound d)
                   (car (wandless--parse-raw-flags (wandless--dict-flag-type d) (cadr f)))))
            ("REP" (when (nth 2 f) (push (cons (nth 1 f) (nth 2 f)) rep)))
            ("MAP" (when (and (cadr f) (not (string-match-p "\\`[0-9]+\\'" (cadr f))))
                     (push (wandless--parse-map-entry (cadr f)) map)))
            ("ICONV" (when (nth 2 f) (push (cons (nth 1 f) (nth 2 f)) iconv)))
            ((and kind (or "PFX" "SFX"))
             (when (and af-list (not (wandless--dict-af d)))
               (setf (wandless--dict-af d) (vconcat [nil] (reverse af-list))))
             (let* ((key (concat kind ":" (or (nth 1 f) "")))
                    (h (gethash key headers)))
               (if (not (and h (> (cdr h) 0)))
                   ;; Header: PFX flag cross count
                   (puthash key (cons (equal (nth 2 f) "Y")
                                      (string-to-number (or (nth 3 f) "0")))
                            headers)
                 ;; Rule: PFX flag strip affix[/cont] [cond [morph...]]
                 (setcdr h (1- (cdr h)))
                 (let* ((suffixp (equal kind "SFX"))
                        (flag (car (wandless--parse-raw-flags
                                    (wandless--dict-flag-type d) (nth 1 f))))
                        (strip (if (equal (nth 2 f) "0") "" (or (nth 2 f) "")))
                        (a (or (nth 3 f) ""))
                        (slash (string-search "/" a))
                        (affix (if slash (substring a 0 slash) a))
                        (affix (if (equal affix "0") "" affix))
                        (cont (and slash (wandless--parse-flags d (substring a (1+ slash)))))
                        (c (wandless--compile-cond (nth 4 f) suffixp))
                        (rule (vector flag strip affix (car c) (cdr c) cont (car h)))
                        (table (if suffixp sfx pfx)))
                   (push rule (gethash affix table))
                   (if suffixp
                       (setq max-s (max max-s (length affix)))
                     (setq max-p (max max-p (length affix))))))))))))
    (when (and af-list (not (wandless--dict-af d)))
      (setf (wandless--dict-af d) (vconcat [nil] (reverse af-list))))
    ;; Keep rules in file order.
    (maphash (lambda (k v) (puthash k (nreverse v) sfx)) sfx)
    (maphash (lambda (k v) (puthash k (nreverse v) pfx)) pfx)
    ;; Index suffix rules by the continuation flags they allow, for
    ;; two-level suffix stripping.
    (let ((twofold (make-hash-table)))
      (maphash (lambda (affix rules)
                 (dolist (r rules)
                   (dolist (cf (aref r 5))
                     (let ((tbl (or (gethash cf twofold)
                                    (puthash cf (make-hash-table :test 'equal) twofold))))
                       (push r (gethash affix tbl))))))
               sfx)
      (setf (wandless--dict-twofold d) (and (> (hash-table-count twofold) 0) twofold)))
    (setf (wandless--dict-sfx d) sfx
          (wandless--dict-pfx d) pfx
          (wandless--dict-max-sfx d) max-s
          (wandless--dict-max-pfx d) max-p
          (wandless--dict-rep d) (nreverse rep)
          (wandless--dict-map d) (nreverse map)
          (wandless--dict-iconv d) (nreverse iconv))))

(defun wandless--load-dic (d file coding)
  "Parse word list FILE (in CODING) into dictionary D."
  (let ((words (make-hash-table :test 'equal :size 120000))
        (bad (delq nil (list (wandless--dict-needaffix d)
                             (wandless--dict-forbidden d)
                             (wandless--dict-onlyincompound d)))))
    (with-temp-buffer
      (let ((coding-system-for-read coding))
        (insert-file-contents file))
      (goto-char (point-min))
      (when (looking-at "[ \t]*[0-9]+[ \t]*$")
        (forward-line 1))
      (while (not (eobp))
        (when (looking-at "\\(\\(?:[^/\t \n\\]\\|\\\\.\\)+\\)\\(?:/\\([^\t \n]*\\)\\)?")
          (let* ((word (match-string-no-properties 1))
                 (word (if (string-search "\\" word)
                           (replace-regexp-in-string "\\\\\\(.\\)" "\\1" word)
                         word))
                 (flags (wandless--parse-flags d (match-string-no-properties 2)))
                 (alone (not (cl-some (lambda (b) (memq b flags)) bad)))
                 (old (gethash word words)))
            (puthash word
                     (let ((v (append flags old)))
                       (if (and alone (not (memq 'root v))) (cons 'root v) v))
                     words)))
        (forward-line 1)))
    (setf (wandless--dict-words d) words)))

(defvar wandless--loaded (make-hash-table :test 'equal)
  "Hash of dictionary name -> loaded `wandless--dict'.")

(defun wandless--resolve-name (name)
  (or (cdr (assoc name wandless-dictionary-aliases)) name))

(defun wandless--dict-file (name ext)
  (expand-file-name (concat name ext) wandless-directory))

(defun wandless--parse-dict (name)
  "Parse NAME.aff and NAME.dic into a new dictionary object."
  (let ((aff (wandless--dict-file name ".aff"))
        (dic (wandless--dict-file name ".dic")))
    (unless (and (file-readable-p aff) (file-readable-p dic))
      (error "wandless: dictionary %s not found in %s; try M-x wandless-download-dictionaries"
             name wandless-directory))
    (let ((coding (wandless--aff-coding aff))
          (d (wandless--make-dict :name name)))
      (wandless--load-aff d aff coding)
      (wandless--load-dic d dic coding)
      d)))

;;;;; Compiled cache: parsed tables + Bloom filter, built once

(defconst wandless--cache-format 1
  "Bump when the layout of `wandless--dict' or the cache changes.")

(defun wandless--cache-file (name)
  (expand-file-name (concat name ".wandless") wandless-directory))

(defun wandless--cache-stamp (name)
  "Identifies the sources a cache was built from.
The Emacs version is included because the Bloom filter uses `sxhash-equal'."
  (list wandless--cache-format emacs-version
        (mapcar (lambda (ext)
                  (let ((a (file-attributes (wandless--dict-file name ext))))
                    (list (file-attribute-size a)
                          (format-time-string "%s" (file-attribute-modification-time a)))))
                '(".aff" ".dic"))))

(defun wandless--read-cache (name)
  "Return the cached dictionary NAME if it is up to date, else nil."
  (let ((file (wandless--cache-file name)))
    (when (file-readable-p file)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-emacs))
          (insert-file-contents file))
        (goto-char (point-min))
        (condition-case nil
            (and (equal (read (current-buffer)) (wandless--cache-stamp name))
                 (let ((d (read (current-buffer))))
                   (and (wandless--dict-p d) d)))
          (error nil))))))

(defun wandless--write-cache (name d)
  (let ((index (wandless--dict-index-cache d)))
    (setf (wandless--dict-index-cache d) nil) ; rebuilt quickly on demand
    (unwind-protect
        (condition-case err
            (let ((print-length nil) (print-level nil) (print-circle nil)
                  (coding-system-for-write 'utf-8-emacs))
              (with-temp-file (wandless--cache-file name)
                (prin1 (wandless--cache-stamp name) (current-buffer))
                (insert "\n")
                (prin1 d (current-buffer))
                (insert "\n")))
          (error (message "wandless: could not write cache for %s: %s"
                          name (error-message-string err))))
      (setf (wandless--dict-index-cache d) index))))

(defun wandless--compile (name)
  "Parse dictionary NAME, build its Bloom filter and save the cache."
  (let ((reporter (make-progress-reporter
                   (format "wandless: compiling %s into %s (only needed once)..."
                           name (abbreviate-file-name (wandless--cache-file name)))))
        (d (wandless--parse-dict name)))
    (wandless--build-bloom d)
    (wandless--write-cache name d)
    (progress-reporter-done reporter)
    d))

(defun wandless--get-dict (name)
  "Return the loaded dictionary NAME, loading or compiling it if needed."
  (let ((name (wandless--resolve-name name)))
    (or (gethash name wandless--loaded)
        (puthash name
                 (or (wandless--read-cache name) (wandless--compile name))
                 wandless--loaded))))

(defun wandless--dicts-for (name)
  "Return the list of dictionaries for NAME, which may be comma-separated."
  (mapcar #'wandless--get-dict
          (split-string (wandless--resolve-name
                         (or name wandless-default-dictionary))
                        "[, ]+" t)))

(defun wandless--available-dictionaries ()
  "Return names that can be used with wandless."
  (let* ((files (and (file-directory-p wandless-directory)
                     (directory-files wandless-directory nil "\\.aff\\'")))
         (names (cl-remove-if-not
                 (lambda (n) (file-readable-p (wandless--dict-file n ".dic")))
                 (mapcar #'file-name-sans-extension files)))
         (ok (lambda (n) (cl-every (lambda (p) (member (wandless--resolve-name p) names))
                                   (split-string n "," t)))))
    (append names
            (cl-remove-if-not ok wandless-combined-dictionaries)
            (cl-loop for (alias . target) in wandless-dictionary-aliases
                     when (member target names) collect alias))))

;;;; Checking

(defsubst wandless--sfx-cond-ok (r stem)
  (let ((re (aref r 3)))
    (or (null re)
        (let ((n (aref r 4)) (len (length stem)))
          (and (>= len n) (string-match-p re stem (- len n)))))))

(defsubst wandless--pfx-cond-ok (r stem)
  (let ((re (aref r 3)))
    (or (null re)
        (and (>= (length stem) (aref r 4)) (string-match-p re stem)))))

(defun wandless--sfx2-check (d stem outer)
  "Non-nil if STEM is root + suffix whose continuation allows flag OUTER."
  (let* ((tbl (gethash outer (wandless--dict-twofold d)))
         (words (wandless--dict-words d))
         (len (length stem))
         (i len)
         (min-i (max 1 (- len (wandless--dict-max-sfx d))))
         found)
    (while (and (not found) (>= i min-i))
      (let ((rules (gethash (substring stem i) tbl)))
        (when rules
          (let ((base (substring stem 0 i)))
            (while (and rules (not found))
              (let* ((r (car rules)) (root (concat base (aref r 1))))
                (when (wandless--sfx-cond-ok r root)
                  (setq found (memq (aref r 0) (gethash root words)))))
              (setq rules (cdr rules))))))
      (setq i (1- i)))
    found))

(defun wandless--sfx-check (d w need)
  "Non-nil if W is a root of D plus a suffix.
NEED, when non-nil, is a prefix flag the root must also carry (the
suffix must then allow cross products)."
  (let* ((words (wandless--dict-words d))
         (sfx (wandless--dict-sfx d))
         (twofold (wandless--dict-twofold d))
         (len (length w))
         (i len)
         (min-i (max 1 (- len (wandless--dict-max-sfx d))))
         found)
    (while (and (not found) (>= i min-i))
      (let ((rules (gethash (substring w i) sfx)))
        (when rules
          (let ((base (substring w 0 i)))
            (while (and rules (not found))
              (let* ((r (car rules)) (flag (aref r 0))
                     (stem (concat base (aref r 1))))
                (when (and (or (null need) (aref r 6))
                           (wandless--sfx-cond-ok r stem))
                  (let ((e (gethash stem words)))
                    (setq found
                          (or (and (memq flag e) (or (null need) (memq need e)))
                              (and (null need) twofold (gethash flag twofold)
                                   (wandless--sfx2-check d stem flag)))))))
              (setq rules (cdr rules))))))
      (setq i (1- i)))
    found))

(defun wandless--pfx-check (d w)
  "Non-nil if W is a prefix plus a root (optionally plus a suffix) of D."
  (let* ((words (wandless--dict-words d))
         (pfx (wandless--dict-pfx d))
         (len (length w))
         (max-i (min (wandless--dict-max-pfx d) (1- len)))
         (i 1)
         found)
    (while (and (not found) (<= i max-i))
      (let ((rules (gethash (substring w 0 i) pfx)))
        (when rules
          (let ((rest (substring w i)))
            (while (and rules (not found))
              (let* ((r (car rules)) (stem (concat (aref r 1) rest)))
                (when (wandless--pfx-cond-ok r stem)
                  (setq found (or (memq (aref r 0) (gethash stem words))
                                  (and (aref r 6)
                                       (wandless--sfx-check d stem (aref r 0)))))))
              (setq rules (cdr rules))))))
      (setq i (1+ i)))
    found))

(defun wandless--check-in (d w)
  "Non-nil if W, exactly as cased, is a word of dictionary D."
  (or (memq 'root (gethash w (wandless--dict-words d)))
      (wandless--sfx-check d w nil)
      (wandless--pfx-check d w)))

(defun wandless--initcap (s)
  (if (string-empty-p s) s
    (concat (upcase (substring s 0 1)) (substring s 1))))

(defun wandless--case-type (w)
  "Return `lower', `upper', `init' or `mixed' for word W."
  (let ((lw (downcase w)))
    (cond ((string= w lw) 'lower)
          ((string= w (upcase w)) 'upper)
          ((string= w (wandless--initcap lw)) 'init)
          (t 'mixed))))

(defun wandless--case-variants (w)
  "Spellings of W to look up: \"Casa\" may be \"casa\", \"CASA\" may be \"Casa\"."
  (pcase (wandless--case-type w)
    ('lower (list w))
    ('init (list w (downcase w)))
    ('upper (let ((lw (downcase w))) (list w (wandless--initcap lw) lw)))
    (_ (list w))))

;;;; Engine state (one active configuration, like one ispell process)

(defvar wandless--dicts nil "Dictionaries in use.")
(defvar wandless--personal (make-hash-table :test 'equal))
(defvar wandless--session (make-hash-table :test 'equal))
(defvar wandless--personal-file nil)
(defvar wandless--cache (make-hash-table :test 'equal))
(defvar wandless--prohibited (make-hash-table :test 'equal)
  "Lowercase words from `wandless-prohibited-words' for the active dictionaries.")
(defvar wandless--terse nil)
(defvar wandless--tex nil)
(defvar wandless--partial "" "Incomplete input line from ispell.")
(defvar wandless--no-suggestions nil
  "Non-nil while flyspell scans a region: report misspellings without suggestions.")

(defun wandless--iconv (w)
  (dolist (d wandless--dicts w)
    (dolist (c (wandless--dict-iconv d))
      (when (string-search (car c) w)
        (setq w (string-replace (car c) (cdr c) w))))))

(defun wandless-valid-p (word)
  "Return non-nil if WORD is spelled correctly with the active dictionaries."
  (let* ((w (wandless--iconv word))
         (hit (gethash w wandless--cache)))
    (if hit
        (eq hit t)
      (let ((ok (cl-some (lambda (v)
                           (or (gethash v wandless--personal)
                               (gethash v wandless--session)
                               (and (not (gethash (downcase v) wandless--prohibited))
                                    (cl-some (lambda (d) (wandless--check-in d v))
                                             wandless--dicts))))
                         (wandless--case-variants w))))
        (when (> (hash-table-count wandless--cache) 50000)
          (clrhash wandless--cache))
        (puthash w (if ok t 'no) wandless--cache)
        (and ok t)))))

(defun wandless--nosuggest-p (w)
  (let ((lw (downcase w)))
    (cl-some (lambda (d)
               (let ((f (wandless--dict-nosuggest d)))
                 (and f (or (memq f (gethash w (wandless--dict-words d)))
                            (memq f (gethash lw (wandless--dict-words d)))))))
             wandless--dicts)))

;;;; Suggestions

(defun wandless--try-chars ()
  "Lowercase characters to try when inserting/replacing, most likely first."
  (let (chars)
    (dolist (d wandless--dicts)
      (dolist (c (string-to-list (or (wandless--dict-try d) "")))
        (when (and (eq c (downcase c)) (not (memq c chars)))
          (push c chars))))
    (if chars (nreverse chars) (string-to-list "esianrtolcdugmphbyfvkwzxjq"))))

(defun wandless--map-groups ()
  "Hash char -> list of related chars (from MAP)."
  (let ((h (make-hash-table)))
    (dolist (d wandless--dicts)
      (dolist (group (wandless--dict-map d))
        (let ((lower (cl-remove-if-not (lambda (c) (eq c (downcase c))) group)))
          (dolist (c lower)
            (puthash c (cl-union (remove c lower) (gethash c h)) h)))))
    h))

(defun wandless--rep-candidates (b)
  "Candidates from the REP tables applied to B."
  (let (out)
    (dolist (d wandless--dicts)
      (dolist (r (wandless--dict-rep d))
        (let* ((from (car r))
               (to (string-replace "_" " " (cdr r)))
               (start-only (string-prefix-p "^" from))
               (end-only (and (string-suffix-p "$" from) (> (length from) 1)))
               (from (substring from (if start-only 1 0)
                                (if end-only (1- (length from)) nil)))
               (pos 0))
          (unless (string-empty-p from)
            (while (setq pos (string-search from b pos))
              (when (and (or (not start-only) (= pos 0))
                         (or (not end-only) (= (+ pos (length from)) (length b))))
                (push (concat (substring b 0 pos) to (substring b (+ pos (length from))))
                      out))
              (setq pos (1+ pos)))))))
    (nreverse out)))

(defun wandless--map-candidates (b groups)
  "Candidates from B swapping related characters (accents) from GROUPS."
  (let ((positions (cl-loop for i from 0 below (length b)
                            when (gethash (aref b i) groups) collect i))
        (out (list b)))
    (if (> (length positions) 6)
        ;; Too many: single substitutions only.
        (dolist (i positions)
          (let ((pre (substring b 0 i)) (post (substring b (1+ i))))
            (dolist (c (gethash (aref b i) groups))
              (push (concat pre (string c) post) out))))
      (dolist (i positions)
        (let (more)
          (dolist (s out)
            (let ((pre (substring s 0 i)) (post (substring s (1+ i))))
              (dolist (c (gethash (aref b i) groups))
                (push (concat pre (string c) post) more))))
          (setq out (append out more)))))
    (delete b out)))

(defun wandless--confusion-candidates (b)
  "Candidates from B with sound-alike substitutions, as (STRING . NSUBS)."
  (let ((pairs (cl-loop for d in wandless--dicts
                        append (wandless--dict-confusions d)))
        occ out)
    ;; Occurrences: (POS LEN TO).
    (dolist (p (delete-dups pairs))
      (let ((pos 0))
        (while (setq pos (string-search (car p) b pos))
          (push (list pos (length (car p)) (cdr p)) occ)
          (setq pos (1+ pos)))))
    (setq occ (sort occ (lambda (x y) (< (car x) (car y)))))
    (cl-flet ((apply1 (s o shift)
                (let ((pos (+ (nth 0 o) shift)))
                  (concat (substring s 0 pos) (nth 2 o) (substring s (+ pos (nth 1 o)))))))
      (dolist (o occ)
        (push (cons (apply1 b o 0) 1) out))
      (when (<= (length occ) 14)
        (cl-loop for (o1 . rest) on occ
                 do (dolist (o2 rest)
                      (when (>= (nth 0 o2) (+ (nth 0 o1) (nth 1 o1)))
                        (push (cons (apply1 (apply1 b o1 0) o2
                                            (- (length (nth 2 o1)) (nth 1 o1)))
                                    2)
                              out))))))
    (nreverse out)))

(defun wandless--dict-confusions (d)
  (cl-loop for (prefix . ps) in wandless-confusions
           when (string-prefix-p prefix (wandless--dict-name d))
           append ps))

;;;;; Character helpers

(defconst wandless--accent-table
  (let ((tbl (make-char-table 'wandless-accents nil)))
    (cl-loop for (from . to) in '(("áàâä" . ?a) ("éèêë" . ?e) ("íìîï" . ?i)
                                  ("óòôö" . ?o) ("úùûü" . ?u))
             do (dolist (c (string-to-list from)) (aset tbl c to)))
    tbl)
  "Accented vowel -> base vowel.")

(defsubst wandless--base-char (c)
  (or (aref wandless--accent-table c) c))

(defconst wandless--keyboard
  (let ((h (make-hash-table)))
    (cl-loop for row in '("qwertyuiop" "asdfghjklñ" "zxcvbnm") for r from 0
             do (cl-loop for c across row for col from 0
                         do (puthash c (cons r col) h)))
    h)
  "Character -> (ROW . COLUMN) on a QWERTY keyboard.")

(defun wandless--adjacent-keys-p (a b)
  (let ((pa (gethash (wandless--base-char a) wandless--keyboard))
        (pb (gethash (wandless--base-char b) wandless--keyboard)))
    (and pa pb
         (let ((dr (abs (- (car pa) (car pb)))) (dc (- (cdr pb) (cdr pa))))
           (or (and (= dr 0) (= (abs dc) 1))
               ;; Rows are staggered: below-left and below-right neighbours.
               (and (= dr 1) (<= -1 dc 1)))))))

(defun wandless--equiv-table ()
  "Hash char -> canonical char, merging letters that sound alike (first chars)."
  (let ((h (make-hash-table)) (changed t))
    (dolist (d wandless--dicts)
      (dolist (p (wandless--dict-confusions d))
        (when (and (> (length (car p)) 0) (> (length (cdr p)) 0))
          (let ((a (aref (car p) 0)) (b (aref (cdr p) 0)))
            (unless (eq a b)
              (puthash a (min a b (gethash a h a)) h)
              (puthash b (min a b (gethash b h b)) h))))))
    ;; Propagate to a fixed point so each class has one representative.
    (while changed
      (setq changed nil)
      (dolist (d wandless--dicts)
        (dolist (p (wandless--dict-confusions d))
          (when (and (> (length (car p)) 0) (> (length (cdr p)) 0))
            (let* ((a (aref (car p) 0)) (b (aref (cdr p) 0))
                   (m (min (gethash a h a) (gethash b h b))))
              (unless (and (eq (gethash a h a) m) (eq (gethash b h b) m))
                (puthash a m h) (puthash b m h) (setq changed t)))))))
    h))

(defun wandless--first-key (s equiv)
  "First-letter key of S: lowercase, no accent or silent h, merged by EQUIV."
  (let* ((s (downcase s))
         (s (if (and (> (length s) 1) (eq (aref s 0) ?h)) (substring s 1) s)))
    (and (> (length s) 0)
         (let ((c (wandless--base-char (aref s 0))))
           (gethash c equiv c)))))

;;;;; Bloom filter of all word forms (screens suggestion candidates)

(defconst wandless--bloom-hashes 7)

(defmacro wandless--bloom-do (bv s pos &rest body)
  "Run BODY with POS bound to each bit position of S in BV."
  (declare (indent 3))
  (let ((h (make-symbol "h")) (a (make-symbol "a")) (b (make-symbol "b"))
        (m (make-symbol "m")) (i (make-symbol "i")))
    `(let* ((,h (sxhash-equal ,s))
            (,a (logand ,h #x3FFFFFFF))
            (,b (logior 1 (logand (ash ,h -30) #x3FFFFFFF)))
            (,m (length ,bv)))
       (dotimes (,i wandless--bloom-hashes)
         (let ((,pos (% (+ ,a (* ,i ,b)) ,m)))
           ,@body)))))

(defun wandless--bloom-has (bv s)
  "Nil if S is surely not in Bloom filter BV."
  (catch 'no
    (wandless--bloom-do bv s pos
      (unless (aref bv pos) (throw 'no nil)))
    t))

(defun wandless--build-bloom (d)
  "Expand every root of D into all its forms and store them in a Bloom filter."
  (pcase-let* ((`(,_ ,sbf ,pbf ,_) (wandless--dict-index d))
               (forms (make-hash-table :test 'equal :size 200000)))
    (maphash (lambda (w flags)
               (dolist (f (wandless--forms w flags sbf pbf 0 most-positive-fixnum))
                 (puthash f t forms)))
             (wandless--dict-words d))
    ;; About 10 bits per form: ~1% false positives with 7 hashes.
    (let ((bv (make-bool-vector (max 1024 (* 10 (hash-table-count forms))) nil)))
      (maphash (lambda (f _) (wandless--bloom-do bv f pos (aset bv pos t))) forms)
      (setf (wandless--dict-bloom d) bv))))

(defun wandless--maybe-valid-p (w)
  "Quick screen for suggestion candidates: nil means W is surely not a word."
  (let ((w (wandless--iconv w)))
    (cl-flet ((maybe (v)
                (or (gethash v wandless--personal)
                    (gethash v wandless--session)
                    (cl-some (lambda (d)
                               (let ((bv (wandless--dict-bloom d)))
                                 (or (null bv) (wandless--bloom-has bv v))))
                             wandless--dicts))))
      (or (gethash w wandless--cache)
          (maybe w)
          ;; Other spellings only matter when W has capitals ("Casa" -> "casa").
          (and (let ((case-fold-search nil)) (string-match-p "[[:upper:]]" w))
               (cl-some #'maybe (cdr (wandless--case-variants w))))))))

;;;;; Near forms: words at edit distance 2-3, including inflected forms

(defun wandless--norm (s equiv &optional limit)
  "S lowercased, without accents or a leading silent h, first letter by EQUIV.
With LIMIT, only the first LIMIT characters are returned."
  (let* ((s (downcase (if limit (substring s 0 (min (length s) (1+ limit))) s)))
         (s (if (and (> (length s) 1) (eq (aref s 0) ?h)) (substring s 1) s))
         (s (if (and limit (> (length s) limit)) (substring s 0 limit) s))
         (chars (mapcar #'wandless--base-char s)))
    (when chars
      (setcar chars (gethash (car chars) equiv (car chars))))
    (concat chars)))

(defun wandless--dict-index (d)
  "Return (PREFIX-INDEX SFX-BY-FLAG PFX-BY-FLAG EQUIV) for D, built on first use.
PREFIX-INDEX maps the first three letters of a root, normalized with
`wandless--norm', to a list of (LOWERCASE-ROOT . ROOT)."
  (or (wandless--dict-index-cache d)
      (setf (wandless--dict-index-cache d)
            (let* ((equiv (let ((wandless--dicts (list d))) (wandless--equiv-table)))
                   (pidx (make-hash-table :test 'equal :size 20000))
                   (sbf (make-hash-table))
                   (pbf (make-hash-table)))
              (maphash (lambda (w _)
                         (let ((nw (wandless--norm w equiv 3)))
                           (when (>= (length nw) 3)
                             (push (cons (downcase w) w) (gethash (substring nw 0 3) pidx)))))
                       (wandless--dict-words d))
              (maphash (lambda (_ rules) (dolist (r rules) (push r (gethash (aref r 0) sbf))))
                       (wandless--dict-sfx d))
              (maphash (lambda (_ rules) (dolist (r rules) (push r (gethash (aref r 0) pbf))))
                       (wandless--dict-pfx d))
              (list pidx sbf pbf equiv)))))

(defconst wandless--key-alphabet (string-to-list "abcdefghijklmnopqrstuvwxyzñ'"))

(defun wandless--key-variants (nb)
  "Three-letter keys within one edit of the start of NB (first letter kept)."
  (let ((n (length nb)) keys)
    (when (>= n 3)
      (let ((c0 (aref nb 0)) (c1 (aref nb 1)) (c2 (aref nb 2))
            (c3 (and (> n 3) (aref nb 3))))
        (push (string c0 c1 c2) keys)
        (push (string c0 c2 c1) keys)             ; swapped
        (when c3
          (push (string c0 c2 c3) keys)           ; extra 2nd letter
          (push (string c0 c1 c3) keys))          ; extra 3rd letter
        (dolist (c wandless--key-alphabet)
          (push (string c0 c c2) keys)            ; wrong 2nd
          (push (string c0 c1 c) keys)            ; wrong or missing 3rd
          (push (string c0 c c1) keys))))         ; missing 2nd
    keys))

(defun wandless--forms (root flags sbf pbf lo hi)
  "Forms of ROOT (dictionary FLAGS) whose length is within [LO, HI].
SBF and PBF index suffix and prefix rules by flag."
  (let ((len (length root)) forms cross)
    (when (and (memq 'root flags) (<= lo len hi))
      (push root forms))
    (dolist (f flags)
      (when (integerp f)
        (dolist (r (gethash f sbf))
          (let* ((strip (aref r 1)) (affix (aref r 2))
                 (flen (+ (- len (length strip)) (length affix))))
            (when (and (or (<= lo flen hi) (aref r 5) (aref r 6))
                       (string-suffix-p strip root)
                       (wandless--sfx-cond-ok r root))
              (let ((form (concat (substring root 0 (- len (length strip))) affix)))
                (when (<= lo flen hi) (push form forms))
                (when (aref r 6) (push form cross))
                ;; Two-level suffixes (continuation classes).
                (dolist (cf (aref r 5))
                  (dolist (r2 (gethash cf sbf))
                    (let* ((s2 (aref r2 1))
                           (flen2 (+ (- flen (length s2)) (length (aref r2 2)))))
                      (when (and (<= lo flen2 hi)
                                 (string-suffix-p s2 form)
                                 (wandless--sfx-cond-ok r2 form))
                        (push (concat (substring form 0 (- flen (length s2))) (aref r2 2))
                              forms)))))))))))
    (dolist (f flags)
      (when (integerp f)
        (dolist (r (gethash f pbf))
          (let ((strip (aref r 1)) (affix (aref r 2)))
            (when (and (string-prefix-p strip root) (wandless--pfx-cond-ok r root))
              (let ((n (- (length affix) (length strip))))
                (when (<= lo (+ len n) hi)
                  (push (concat affix (substring root (length strip))) forms))
                (when (aref r 6)
                  (dolist (s cross)
                    (when (and (<= lo (+ (length s) n) hi) (string-prefix-p strip s))
                      (push (concat affix (substring s (length strip))) forms))))))))))
    forms))

(defun wandless--prefix-distance (r s)
  "Smallest edit distance between R and a prefix of S of similar length."
  (let ((n (length r)) (ls (length s)) (best most-positive-fixnum))
    (cl-loop for k from (max 1 (1- n)) to (min ls (1+ n))
             do (setq best (min best (string-distance r (substring s 0 k)))))
    (if (> n ls) (min best (string-distance r s)) best)))

(defun wandless--near-forms (b)
  "Words close to B (lowercase), as a list of (DISTANCE . WORD), closest first.
Roots resembling the start of B are found first; their inflected and
prefixed forms are then compared with the whole of B."
  (let* ((lb (length b))
         (maxd (if (>= lb 7) 3 2))
         (slack (if (>= lb 9) 3 2))       ; long words lose/gain more letters
         (lo (- lb slack)) (hi (+ lb slack))
         out)
    (when (>= lb 4)
      (dolist (d wandless--dicts)
        (pcase-let ((`(,pidx ,sbf ,pbf ,equiv) (wandless--dict-index d))
                    (words (wandless--dict-words d))
                    (seen (make-hash-table :test 'equal))
                    (roots nil))
          ;; B itself, and B without a prefix the dictionary knows ("un", "re"...).
          (dolist (stem (cons b (cl-loop for i from 1 to (min (wandless--dict-max-pfx d) (- lb 4))
                                         when (gethash (substring b 0 i) (wandless--dict-pfx d))
                                         collect (substring b i))))
            (let ((ls (length stem)))
              (dolist (key (wandless--key-variants (wandless--norm stem equiv 4)))
                (dolist (e (gethash key pidx))
                  (unless (gethash (cdr e) seen)
                    (puthash (cdr e) t seen)
                    (let* ((lr (car e)) (root (cdr e)) (n (length lr)))
                      (when (<= n (+ ls slack))
                        (let ((dist (wandless--prefix-distance lr stem)))
                          (when (<= dist (cond ((<= n 4) 1) ((<= n 8) 2) (t 3)))
                            (push (cons dist root) roots))))))))))
          (setq roots (cl-sort roots #'< :key #'car))
          (cl-loop for (_ . root) in roots
                   repeat 150
                   do (dolist (form (wandless--forms root (gethash root words) sbf pbf lo hi))
                        (let ((dist (string-distance b (downcase form))))
                          (when (<= dist maxd)
                            (push (cons dist form) out))))))))
    (cl-sort (delete-dups out) #'< :key #'car)))

;;;;; Ranking candidates

(defsubst wandless--vowel-p (c)
  (memq (wandless--base-char c) '(?a ?e ?i ?o ?u)))

(defun wandless--indel-cost (s k)
  "Cost of inserting/deleting character K of S."
  (let ((c (aref s k)))
    (cond ((or (and (> k 0) (eq c (aref s (1- k))))
               (and (< (1+ k) (length s)) (eq c (aref s (1+ k)))))
           0.5)                         ; doubled letter
          ((eq c ?h) 0.7)               ; silent h
          ((wandless--vowel-p c) 0.8)
          (t 1.0))))

(defvar wandless--cheap-vowels nil
  "Non-nil if vowel-for-vowel substitutions are cheap (bound while suggesting).")

(defun wandless--sub-cost (x y equiv)
  (if (eq x y) 0
    (let ((bx (wandless--base-char x)) (by (wandless--base-char y)))
      (cond ((eq bx by) 0.3)                                      ; accent
            ((eq (gethash bx equiv bx) (gethash by equiv by)) 0.6) ; sounds alike
            ((and wandless--cheap-vowels
                  (wandless--vowel-p x) (wandless--vowel-p y))
             0.7)
            ((wandless--adjacent-keys-p x y) 0.7)                 ; typo
            (t 1.0)))))

(defun wandless--wdist (a b equiv)
  "Weighted edit distance (with transpositions) between lowercase A and B."
  (let* ((la (length a)) (lb (length b)) (w (1+ lb))
         (da (make-vector la 0)) (db (make-vector lb 0))
         (d (make-vector (* (1+ la) w) 0.0)))
    (dotimes (i la) (aset da i (wandless--indel-cost a i)))
    (dotimes (j lb) (aset db j (wandless--indel-cost b j)))
    (dotimes (i la)
      (aset d (* (1+ i) w) (+ (aref d (* i w)) (aref da i))))
    (dotimes (j lb)
      (aset d (1+ j) (+ (aref d j) (aref db j))))
    (let ((i 1))
      (while (<= i la)
        (let ((ca (aref a (1- i))) (dai (aref da (1- i)))
              (row (* i w)) (prev (* (1- i) w)) (j 1))
          (while (<= j lb)
            (let* ((cb (aref b (1- j)))
                   (v (min (+ (aref d (+ prev j)) dai)
                           (+ (aref d (+ row (1- j))) (aref db (1- j)))
                           (+ (aref d (+ prev (1- j)))
                              (if (eq ca cb) 0 (wandless--sub-cost ca cb equiv))))))
              (when (and (> i 1) (> j 1)
                         (eq ca (aref b (- j 2)))
                         (eq (aref a (- i 2)) cb))
                (setq v (min v (+ (aref d (+ (* (- i 2) w) (- j 2))) 0.7))))
              (aset d (+ row j) v))
            (setq j (1+ j))))
        (setq i (1+ i))))
    (aref d (+ (* la w) lb))))

(defun wandless--map-single (s groups)
  "Variants of S with one character replaced by a related one (accents)."
  (let (out)
    (dotimes (i (length s))
      (let ((cs (gethash (aref s i) groups)))
        (when cs
          (let ((pre (substring s 0 i)) (post (substring s (1+ i))))
            (dolist (c cs)
              (push (concat pre (string c) post) out))))))
    (nreverse out)))

(defun wandless-suggest (word)
  "Return a list of suggestions for WORD, best first.
Candidates get a cost by the kind of mistake that would produce WORD
from them (missing accent, sound-alike letters, neighbouring key,
doubled letter...), and are returned cheapest first."
  (let* ((type (wandless--case-type word))
         ;; Multibyte, so that `aset' of accented chars works on ASCII input.
         (b (string-to-multibyte (if (eq type 'lower) word (downcase word))))
         (fix (pcase type
                ('init #'wandless--initcap)
                ('upper #'upcase)
                (_ #'identity)))
         (n (length b))
         (alphabet (wandless--try-chars))
         (groups (wandless--map-groups))
         (equiv (wandless--equiv-table))
         (bkey (wandless--first-key b equiv))
         (langs (mapcar (lambda (d) (substring (wandless--dict-name d) 0
                                               (min 2 (length (wandless--dict-name d)))))
                        wandless--dicts))
         (wandless--cheap-vowels
          (cl-intersection langs wandless-cheap-vowel-languages :test #'equal))
         (split-words (cl-loop for l in langs
                               append (cdr (assoc l wandless-split-words))))
         (costs (make-hash-table :test 'equal))
         (order nil))
    (cl-labels
        ((penalty (c)
           (let ((lc (downcase c)))
             (+
              ;; Changing the first letter is a less likely mistake, except
              ;; for accents, a silent h or sound-alike letters.
              (cond ((eq (wandless--first-key c equiv) bkey) 0)
                    ((and (>= (length lc) 2) (>= n 2)
                          (eq (aref lc 0) (aref b 1)) (eq (aref lc 1) (aref b 0)))
                     0.3)               ; first two letters swapped
                    (t 0.8))
              ;; A proper noun offered for a lowercase word.
              (if (and (eq type 'lower) (not (equal c lc))) 0.5 0))))
         (cand (c &optional cost)
           ;; COST is the price of a special rule (REP, sound-alike...);
           ;; otherwise the weighted edit distance decides.
           (let* ((c (funcall fix c))
                  (old (gethash c costs 'new)))
             (when (eq old 'new)
               (if (and (not (equal c word))
                        ;; REP entries may produce several words ("a lot").
                        (cl-every (lambda (p) (and (wandless--maybe-valid-p p)
                                                   (wandless-valid-p p)))
                                  (split-string c " " t))
                        (not (wandless--nosuggest-p c)))
                   (let ((wd (wandless--wdist b (downcase c) equiv)))
                     (puthash c (+ (if cost (min cost wd) wd) (penalty c)) costs)
                     (push c order))
                 (puthash c 'bad costs)))
             (when (and cost (numberp old))
               (puthash c (min old (+ cost (penalty c))) costs))))
         (two (a z)
           (let ((c (funcall fix (concat a " " z))))
             (when (and (eq (gethash c costs 'new) 'new)
                        (or (> (length a) 1) (member a '("a" "y" "o" "e" "u")))
                        (or (> (length z) 1) (member z '("a" "y" "o" "e" "u")))
                        (wandless-valid-p a) (wandless-valid-p z))
               ;; Cheap when one part is a short function word: "a lot", "de que".
               (puthash c (if (or (member a split-words) (member z split-words)) 1.0 2.4)
                        costs)
               (push c order))))
         (good () (cl-loop for c in order count (< (gethash c costs) 1.0))))
      ;; Capitalization only: "madrid" -> "Madrid", "nasa" -> "NASA".
      (when (eq type 'lower)
        (let ((cap (wandless--initcap word)) (up (upcase word)))
          (puthash cap 'bad costs) (puthash up 'bad costs)
          (cond ((wandless-valid-p cap) (puthash cap 0 costs) (push cap order))
                ((wandless-valid-p up) (puthash up 0 costs) (push up order)))))
      (unless (eq type 'lower) (cand b 0))
      ;; Accents and other MAP-related characters.
      (dolist (c (wandless--map-candidates b groups)) (cand c))
      (dolist (c (wandless--rep-candidates b)) (cand c 1.0))
      ;; Sound-alike letters, possibly plus an accent ("yamo" -> "llamó").
      (dolist (cc (append
                   (wandless--confusion-candidates b)
                   ;; With a silent h added or removed too: "aser" -> "hacer",
                   ;; "haci" -> "así".
                   (when (cl-some #'wandless--dict-confusions wandless--dicts)
                     (mapcar (lambda (cc) (cons (car cc) (1+ (cdr cc))))
                             (cond ((string-prefix-p "h" b)
                                    (wandless--confusion-candidates (substring b 1)))
                                   ((and (> n 0) (wandless--vowel-p (aref b 0)))
                                    (wandless--confusion-candidates (concat "h" b))))))))
        (let ((cost (if (= (cdr cc) 1) 0.7 1.2)))
          (cand (car cc) cost)
          (when (= (cdr cc) 1)
            (dolist (c (wandless--map-single (car cc) groups))
              (cand c (+ cost 0.5))))))
      ;; Swapped characters.
      (dotimes (i (1- n))
        (cand (concat (substring b 0 i)
                      (string (aref b (1+ i)) (aref b i))
                      (substring b (+ i 2)))))
      (dotimes (i (max 0 (- n 2)))
        (cand (concat (substring b 0 i)
                      (string (aref b (+ i 2)) (aref b (1+ i)) (aref b i))
                      (substring b (+ i 3)))))
      ;; Extra character (cheaper if it doubles a neighbour).
      (dotimes (i n)
        (cand (concat (substring b 0 i) (substring b (1+ i)))))
      ;; Missing character (cheaper if it is a doubled letter).
      (dotimes (i (1+ n))
        (let ((pre (substring b 0 i)) (post (substring b i)))
          (dolist (c alphabet)
            (cand (concat pre (string c) post)))))
      ;; Wrong character (cheaper for a neighbouring key).
      (dotimes (i n)
        (let ((pre (substring b 0 i)) (post (substring b (1+ i))))
          (dolist (c alphabet)
            (unless (eq c (aref b i))
              (cand (concat pre (string c) post))))))
      ;; Two words run together.
      (cl-loop for i from 1 below n
               do (two (substring b 0 i) (substring b i)))
      ;; Few good candidates: look further, including inflected forms.
      (when (< (good) 8)
        (cl-loop for (_ . form) in (wandless--near-forms b)
                 do (cand (if (eq type 'lower) form (downcase form))))))
    ;; Common words get a small bonus, enough to break near-ties
    ;; ("brige" -> "bridge" rather than "brine").
    (let ((tables (and (> wandless-frequency-weight 0)
                       (delq nil (mapcar (lambda (d) (wandless--freq-table (wandless--lang d)))
                                         wandless--dicts)))))
      (when tables
        (dolist (c order)
          (puthash c (- (gethash c costs)
                        (* wandless-frequency-weight (wandless--freq-score c tables)))
                   costs))))
    (let* ((sorted (cl-stable-sort (nreverse order) #'< :key (lambda (c) (gethash c costs))))
           (limit (and sorted (+ (gethash (car sorted) costs) 1.6))))
      ;; Drop candidates much worse than the best one.
      (seq-take (cl-remove-if (lambda (c) (> (gethash c costs) limit)) sorted)
                wandless-max-suggestions))))

;;;; Word frequencies (optional, used to rank suggestions)

(defvar wandless--freq-tables (make-hash-table :test 'equal)
  "Language -> hash of lowercase word -> score in [0, 1], or `none'.")

(defun wandless--freq-file (lang)
  (expand-file-name (format "freq-%s.txt" lang) wandless-directory))

(defun wandless--lang (d)
  (let ((name (wandless--dict-name d)))
    (substring name 0 (min 2 (length name)))))

(defun wandless--freq-table (lang)
  "Frequency scores for LANG, read from its freq-LANG.txt on first use.
A word of rank R among N scores 1 - log(R)/log(N+1): 1 for the most
frequent word, close to 0 at the end of the list."
  (let ((v (gethash lang wandless--freq-tables 'unknown)))
    (when (eq v 'unknown)
      (let ((file (wandless--freq-file lang)))
        (setq v (if (not (file-readable-p file))
                    'none
                  (let ((h (make-hash-table :test 'equal :size 60000)) (rank 0))
                    (with-temp-buffer
                      (let ((coding-system-for-read 'utf-8))
                        (insert-file-contents file))
                      (goto-char (point-min))
                      (while (re-search-forward "^\\([^ \t\n]+\\)[ \t]+[0-9]+" nil t)
                        (let ((w (downcase (match-string-no-properties 1))))
                          (setq rank (1+ rank))
                          (unless (gethash w h) (puthash w rank h)))))
                    (let ((lmax (log (1+ rank))))
                      (maphash (lambda (w r) (puthash w (- 1.0 (/ (log r) lmax)) h)) h))
                    h)))
        (puthash lang v wandless--freq-tables)))
    (and (hash-table-p v) v)))

(defun wandless--freq-score (c tables)
  "Frequency score of candidate C in [0, 1] using TABLES (best language).
For a multi-word candidate (\"a lot\") the rarest part counts."
  (if (null tables) 0
    (cl-loop for part in (split-string (downcase c) " " t)
             minimize (cl-loop for h in tables
                               maximize (gethash part h 0)))))

;;;; Personal dictionary

(defun wandless--personal-file-for (dict-name pdict)
  (if pdict
      (expand-file-name pdict)
    (expand-file-name (format "personal-%s.txt"
                              (replace-regexp-in-string
                               "[^[:alnum:]_]+" "+"
                               (wandless--resolve-name
                                (or dict-name wandless-default-dictionary))))
                      wandless-directory)))

(defun wandless--load-personal (file)
  (clrhash wandless--personal)
  (when (file-readable-p file)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8))
        (insert-file-contents file))
      (dolist (line (split-string (buffer-string) "\r?\n" t "[ \t]+"))
        (unless (or (string-prefix-p "personal_ws" line)
                    (string-match-p "\\`[0-9]+\\'" line))
          (puthash (car (split-string line "/")) t wandless--personal))))))

(defun wandless--save-personal ()
  (when wandless--personal-file
    (let (words)
      (maphash (lambda (k _) (push k words)) wandless--personal)
      (make-directory (file-name-directory wandless--personal-file) t)
      (let ((coding-system-for-write 'utf-8))
        (with-temp-file wandless--personal-file
          (dolist (w (sort words #'string<))
            (insert w "\n")))))))

;;;; The "ispell -a" protocol

(defconst wandless--word-re
  "[[:alpha:]0-9̀-ͯ]+\\(?:['’][[:alpha:]0-9̀-ͯ]+\\)*"
  "Regexp for a word: letters, digits and inner apostrophes.")

(defun wandless--setup-engine (dict-name pdict)
  "Prepare the engine for DICT-NAME and personal dictionary PDICT."
  (setq wandless--dicts (wandless--dicts-for dict-name)
        wandless--personal-file (wandless--personal-file-for dict-name pdict)
        wandless--terse nil
        wandless--tex nil
        wandless--partial "")
  (clrhash wandless--session)
  (clrhash wandless--cache)
  (clrhash wandless--prohibited)
  (dolist (d wandless--dicts)
    (cl-loop for (prefix . words) in wandless-prohibited-words
             when (string-prefix-p prefix (wandless--dict-name d))
             do (dolist (w words) (puthash (downcase w) t wandless--prohibited))))
  (wandless--load-personal wandless--personal-file))

(defun wandless--words-in (s &optional start)
  "Return a list of (WORD . POSITION) for words of S to check."
  (let ((pos (or start 0)) out)
    (while (string-match wandless--word-re s pos)
      (let ((w (match-string 0 s)) (b (match-beginning 0)))
        (setq pos (match-end 0))
        (unless (or (< (length w) wandless-min-word-length)
                    (string-match-p "[0-9]" w)
                    (and wandless--tex (> b 0) (eq (aref s (1- b)) ?\\))
                    (wandless--in-url-p s b pos))
          (push (cons w b) out))))
    (nreverse out)))

(defun wandless--in-url-p (s beg end)
  "Non-nil if the word S[BEG..END] is part of a URL, e-mail or file name."
  (let* ((cb (or (cl-position-if (lambda (c) (memq c '(?\s ?\t ?\n ?\( ?< ?\" ?\[)))
                                 s :end beg :from-end t)
                 -1))
         (ce (or (cl-position-if (lambda (c) (memq c '(?\s ?\t ?\n ?\) ?> ?\" ?\])))
                                 s :start end)
                 (length s)))
         (chunk (substring s (1+ cb) ce)))
    (string-match-p "@\\|://\\|\\`www\\.\\|[[:alnum:]]\\.[[:alpha:]]\\{2,4\\}[.,;:]?\\'" chunk)))

(defun wandless--check-line (line start)
  "Return ispell -a output for text LINE, words starting at index START."
  (let ((out nil))
    (dolist (wp (wandless--words-in line start))
      (let ((w (car wp)) (pos (cdr wp)))
        (if (wandless-valid-p w)
            (unless wandless--terse (push "*\n" out))
          (let ((sugg (unless wandless--no-suggestions (wandless-suggest w))))
            (push (if sugg
                      (format "& %s %d %d: %s\n" w (length sugg) pos
                              (mapconcat #'identity sugg ", "))
                    (format "# %s %d\n" w pos))
                  out)))))
    (push "\n" out)
    (apply #'concat (nreverse out))))

(defun wandless--handle-line (line)
  "Process one ispell -a input LINE and return the output string."
  (if (string-empty-p line)
      "\n"
    (let ((arg (substring line 1)))
      (pcase (aref line 0)
        (?* (puthash arg t wandless--personal) (clrhash wandless--cache) "")
        (?& (puthash (downcase arg) t wandless--personal) (clrhash wandless--cache) "")
        (?@ (puthash arg t wandless--session) (clrhash wandless--cache) "")
        (?# (wandless--save-personal) "")
        (?! (setq wandless--terse t) "")
        (?% (setq wandless--terse nil) "")
        (?+ (setq wandless--tex t) "")
        (?- (setq wandless--tex nil) "")
        ((or ?~ ?` ?$) "")
        (?^ (wandless--check-line line 1))
        (_ (wandless--check-line line 0))))))

(defun wandless-process-input (string)
  "Feed STRING (ispell -a input, possibly several lines) to the engine.
Return the output that a real ispell process would print."
  (let* ((text (concat wandless--partial string))
         (lines (split-string text "\n"))
         (out nil))
    ;; The last element is the (possibly empty) incomplete line.
    (setq wandless--partial (car (last lines)))
    (dolist (line (butlast lines))
      (push (wandless--handle-line (string-trim-right line "\r")) out))
    (apply #'concat (nreverse out))))

;;;; Integration with ispell.el and flyspell.el

(defvar wandless--client nil "Client end of the loopback connection (`ispell-process').")
(defvar wandless--server-conn nil "Server end of the loopback connection.")

(defun wandless--ours-p ()
  (and wandless--client (eq ispell-process wandless--client)))

(defun wandless--close ()
  (dolist (p (list wandless--server-conn wandless--client))
    (when (processp p) (delete-process p)))
  (setq wandless--server-conn nil wandless--client nil))

(defun wandless--start-process ()
  "Replacement for `ispell-start-process'."
  (setq ispell-buffer-local-name nil)
  (wandless--setup-engine ispell-current-dictionary
                           ispell-current-personal-dictionary)
  (wandless--close)
  (let* (conn
         (server (make-network-process
                  :name "wandless-listener" :server t :host "127.0.0.1"
                  :service t :family 'ipv4 :noquery t :coding 'utf-8
                  :log (lambda (_server c _msg) (setq conn c))))
         (client (condition-case err
                     (make-network-process
                      :name "wandless" :host "127.0.0.1"
                      :service (process-contact server :service)
                      :family 'ipv4 :noquery t :coding 'utf-8
                      :filter #'ispell-filter)
                   (error (delete-process server) (signal (car err) (cdr err))))))
    (unwind-protect
        (with-timeout (5 (delete-process client)
                         (error "wandless: loopback connection failed"))
          (while (not conn) (accept-process-output nil 0.01)))
      (delete-process server))
    (set-process-coding-system conn 'utf-8 'utf-8)
    (set-process-filter conn #'ignore)
    (set-process-query-on-exit-flag conn nil)
    (setq wandless--client client wandless--server-conn conn)
    (process-send-string
     conn (format "@(#) International Ispell Version 3.1.20 (but really Claude's vibecoded spell checker written in Emacs Lisp %s)\n"
                  wandless-version))
    client))

(defun wandless--send-string-a (orig string)
  (if (not (wandless--ours-p))
      (funcall orig string)
    (let ((out (wandless-process-input string)))
      (when (and (not (string-empty-p out)) (process-live-p wandless--server-conn))
        (process-send-string wandless--server-conn out)))))

(defun wandless--process-status-a (orig)
  (if (wandless--ours-p)
      (if (process-live-p wandless--client) 'run 'exit)
    (funcall orig)))

(defun wandless--kill-a (&rest _)
  (when (and (wandless--ours-p) (processp wandless--server-conn))
    (delete-process wandless--server-conn)
    (setq wandless--server-conn nil)))

(defun wandless--check-version (&optional interactivep)
  "Replacement for `ispell-check-version'."
  (interactive "p")
  (setq ispell-really-aspell nil
        ispell-really-hunspell nil
        ispell-really-enchant nil
        ispell-encoding8-command nil)
  (when interactivep
    (message "wandless %s (pure Emacs Lisp, Hunspell dictionaries in %s)"
             wandless-version wandless-directory)))

(defun wandless--dictionary-alist ()
  (let ((otherchars (encode-coding-string "['’]" 'utf-8)))
    (mapcar (lambda (name)
              (list name "[[:alpha:]]" "[^[:alpha:]]" otherchars t nil nil 'utf-8))
            (cons nil (delete-dups (append (wandless--available-dictionaries)
                                           (list wandless-default-dictionary)))))))

(defvar ispell-base-dicts-override-alist)

(defun wandless--init-alist-h ()
  "Make ispell list our dictionaries (runs in `ispell-set-spellchecker-params')."
  (when wandless-mode
    (setq ispell-dictionary-base-alist nil
          ispell-base-dicts-override-alist (wandless--dictionary-alist))))

(defvar flyspell-external-ispell-buffer)
(defvar flyspell-large-region-buffer)
(defvar flyspell-large-region-beg)
(defvar flyspell-large-region-end)
(defvar flyspell-issue-message-flag)
(declare-function flyspell-accept-buffer-local-defs "flyspell")
(declare-function flyspell-process-localwords "flyspell")
(declare-function flyspell-delete-region-overlays "flyspell")
(declare-function flyspell-check-region-doublons "flyspell")
(declare-function flyspell-external-point-words "flyspell")

(defun wandless--flyspell-large-region-a (orig beg end)
  "Check a large region in Lisp instead of running \"ispell -l\"."
  (if (not wandless-mode)
      (funcall orig beg end)
    (let ((curbuf (current-buffer))
          (buffer (get-buffer-create "*flyspell-region*")))
      (setq flyspell-external-ispell-buffer buffer
            flyspell-large-region-buffer curbuf
            flyspell-large-region-beg beg
            flyspell-large-region-end end)
      (flyspell-accept-buffer-local-defs)
      (with-current-buffer buffer (erase-buffer))
      (when flyspell-issue-message-flag (message "Checking region..."))
      (ispell-set-spellchecker-params)
      (ispell-init-process)
      (let ((bad (cl-loop for (w . _) in (wandless--words-in
                                          (buffer-substring-no-properties beg end))
                          unless (wandless-valid-p w) collect w)))
        (with-current-buffer buffer
          (dolist (w bad) (insert w "\n"))))
      (flyspell-process-localwords buffer)
      (flyspell-delete-region-overlays beg end)
      (flyspell-check-region-doublons beg end)
      (flyspell-external-point-words))))

(defun wandless--no-suggestions-a (orig &rest args)
  "Skip suggestions while flyspell scans a region (it only highlights)."
  (let ((wandless--no-suggestions t))
    (apply orig args)))

(defvar wandless--saved-program-name nil)

;;;###autoload
(define-minor-mode wandless-mode
  "Use wandless, a pure Emacs Lisp spell checker, as the ispell backend.
All `ispell' and `flyspell' commands keep working; words are checked
with the Hunspell dictionaries found in `wandless-directory'."
  :global t
  :group 'wandless
  (ispell-kill-ispell t)
  (wandless--close)
  (if wandless-mode
      (progn
        (unless (equal ispell-program-name "wandless")
          (setq wandless--saved-program-name ispell-program-name))
        (setq ispell-program-name "wandless")
        (advice-add 'ispell-check-version :override #'wandless--check-version)
        (advice-add 'ispell-start-process :override #'wandless--start-process)
        (advice-add 'ispell-send-string :around #'wandless--send-string-a)
        (advice-add 'ispell-process-status :around #'wandless--process-status-a)
        (advice-add 'ispell-kill-ispell :before #'wandless--kill-a)
        (advice-add 'flyspell-large-region :around #'wandless--flyspell-large-region-a)
        (advice-add 'flyspell-small-region :around #'wandless--no-suggestions-a)
        (advice-add 'flyspell-external-point-words :around #'wandless--no-suggestions-a)
        (add-hook 'ispell-initialize-spellchecker-hook #'wandless--init-alist-h))
    (advice-remove 'ispell-check-version #'wandless--check-version)
    (advice-remove 'ispell-start-process #'wandless--start-process)
    (advice-remove 'ispell-send-string #'wandless--send-string-a)
    (advice-remove 'ispell-process-status #'wandless--process-status-a)
    (advice-remove 'ispell-kill-ispell #'wandless--kill-a)
    (advice-remove 'flyspell-large-region #'wandless--flyspell-large-region-a)
    (advice-remove 'flyspell-small-region #'wandless--no-suggestions-a)
    (advice-remove 'flyspell-external-point-words #'wandless--no-suggestions-a)
    (remove-hook 'ispell-initialize-spellchecker-hook #'wandless--init-alist-h)
    (when (equal ispell-program-name "wandless")
      (setq ispell-program-name (or wandless--saved-program-name "ispell"))))
  ;; Force ispell to rebuild its dictionary list on next use.
  (setq ispell-last-program-name nil))

;;;; Commands

(defun wandless-reload ()
  "Forget loaded dictionaries so they are read again from disk."
  (interactive)
  (clrhash wandless--loaded)
  (clrhash wandless--freq-tables)
  (ispell-kill-ispell t)
  (setq ispell-last-program-name nil)
  (message "wandless: dictionaries will be reloaded from %s on next use"
           (abbreviate-file-name (expand-file-name wandless-directory))))

(defun wandless-compile-dictionaries (&optional names)
  "Rebuild the compiled cache (NAME.wandless) of dictionaries NAMES.
Interactively, or with NAMES nil, rebuild all installed dictionaries.
This is done automatically when a dictionary is first used or its
files change; the command is only needed to do it ahead of time."
  (interactive)
  (dolist (name (or names (cl-remove-if (lambda (n) (string-search "," n))
                                        (cl-remove-if-not
                                         (lambda (n) (file-exists-p (wandless--dict-file n ".aff")))
                                         (wandless--available-dictionaries)))))
    (let ((name (wandless--resolve-name name)))
      (puthash name (wandless--compile name) wandless--loaded))))

(defvar url-http-end-of-headers)

(defun wandless--fetch (url file)
  "Download URL into a temporary file next to FILE and return its name.
Signal an error, naming URL, on HTTP errors or if the content does not
look like a Hunspell .aff/.dic file or a frequency list (.txt)."
  (let ((buf (url-retrieve-synchronously url t t 120))
        (ext (file-name-extension file)))
    (unless buf
      (error "wandless: no response from %s" url))
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          (let ((status (and (looking-at "HTTP/[0-9.]+ \\([0-9]+\\)")
                             (string-to-number (match-string 1)))))
            (unless (eql status 200)
              (error "wandless: download failed (HTTP %s) from %s"
                     (or status "no status") url)))
          (goto-char (or (and (boundp 'url-http-end-of-headers)
                              (markerp url-http-end-of-headers)
                              (marker-position url-http-end-of-headers))
                         (progn (re-search-forward "\r?\n\r?\n") (point))))
          (skip-chars-forward "\r\n")
          (let ((start (point)))
            (unless (pcase ext
                      ("dic" (looking-at "[ \t]*[0-9]+[ \t]*\r?$"))
                      ("txt" (looking-at "[^ \t\n]+[ \t]+[0-9]+[ \t]*\r?$"))
                      (_ (re-search-forward "^\\(SET\\|SFX\\|PFX\\|TRY\\)[ \t]" nil t)))
              (error "wandless: %s does not look like a %s" url
                     (if (equal ext "txt") "word frequency list" (concat "Hunspell ." ext " file"))))
            (let ((tmp (make-temp-file (expand-file-name (concat "." (file-name-nondirectory file) "-")
                                                         (file-name-directory file))))
                  (coding-system-for-write 'no-conversion))
              (write-region start (point-max) tmp nil 'silent)
              tmp)))
      (kill-buffer buf))))

;;;###autoload
(defun wandless-download-dictionaries (names)
  "Download Hunspell dictionaries NAMES from the LibreOffice repository.
Each NAME.aff and NAME.dic is fetched from `wandless-download-base-url'
and saved into `wandless-directory', replacing any previous copy; then
the dictionary is compiled into NAME.wandless.  Every step is logged in the
*Messages* buffer."
  (interactive
   (let ((names (completing-read-multiple
                 "Download dictionaries (comma-separated): "
                 (mapcar #'car wandless-download-alist) nil t "en_US,es_ES")))
     (unless (yes-or-no-p
              (format "Download %s from %s%s into %s? "
                      (mapconcat #'identity names ", ")
                      wandless-download-base-url
                      (let ((langs (wandless--frequency-langs names)))
                        (if langs
                            (format " and word frequencies for %s from %s"
                                    (mapconcat #'identity langs ", ")
                                    wandless-frequency-base-url)
                          ""))
                      (abbreviate-file-name (expand-file-name wandless-directory))))
       (user-error "Download cancelled"))
     (list names)))
  (require 'url)
  (let ((dir (abbreviate-file-name (expand-file-name wandless-directory)))
        saved)
    (dolist (name names)
      (unless (assoc name wandless-download-alist)
        (user-error "wandless: unknown dictionary %s (known: %s)" name
                    (mapconcat #'car wandless-download-alist ", "))))
    (unless (file-directory-p dir)
      (message "wandless: creating directory %s" dir)
      (make-directory dir t))
    (message "wandless: downloading %s from %s into %s"
             (mapconcat #'identity names ", ") wandless-download-base-url dir)
    (dolist (name names)
      (let ((path (cdr (assoc name wandless-download-alist)))
            tmps)
        (unwind-protect
            (progn
              ;; Fetch both files before replacing anything, so a failure
              ;; never leaves a mismatched .aff/.dic pair behind.
              (dolist (ext '(".aff" ".dic"))
                (let ((url (concat wandless-download-base-url path ext))
                      (file (wandless--dict-file name ext)))
                  (message "wandless: GET %s -> %s" url (abbreviate-file-name file))
                  (push (cons (wandless--fetch url file) file) tmps)))
              (dolist (tf (reverse tmps))
                (rename-file (car tf) (cdr tf) t)
                (message "wandless: saved %s (%s)" (abbreviate-file-name (cdr tf))
                         (file-size-human-readable
                          (file-attribute-size (file-attributes (cdr tf)))))
                (push (cdr tf) saved))
              (setq tmps nil))
          (dolist (tf tmps)
            (when (file-exists-p (car tf)) (delete-file (car tf)))))))
    (let ((langs (wandless--frequency-langs names)))
      (when langs
        (wandless-download-frequencies langs)
        (setq saved (append saved langs))))
    (wandless-reload)
    (wandless-compile-dictionaries names)
    (message "wandless: done. %s installed in %s (%d files downloaded, compiled to %s). Details in *Messages*."
             (mapconcat #'identity names ", ") dir (length saved)
             (mapconcat (lambda (n) (concat n ".wandless")) names ", "))))

(defun wandless--frequency-langs (names)
  "Languages of dictionary NAMES that have a known frequency list."
  (delete-dups (cl-loop for n in names
                        for lang = (substring n 0 (min 2 (length n)))
                        when (assoc lang wandless-frequency-alist) collect lang)))

;;;###autoload
(defun wandless-download-frequencies (langs)
  "Download word frequency lists for languages LANGS (\"en\", \"es\"...).
Each list is fetched from `wandless-frequency-base-url' and saved as
freq-LANG.txt in `wandless-directory'.  Suggestions then rank common
words a little higher, see `wandless-frequency-weight'."
  (interactive
   (let ((langs (completing-read-multiple
                 "Download frequency lists for (comma-separated): "
                 (mapcar #'car wandless-frequency-alist) nil t "en,es")))
     (unless (yes-or-no-p
              (format "Download word frequencies for %s from %s into %s? "
                      (mapconcat #'identity langs ", ") wandless-frequency-base-url
                      (abbreviate-file-name (expand-file-name wandless-directory))))
       (user-error "Download cancelled"))
     (list langs)))
  (require 'url)
  (make-directory wandless-directory t)
  (dolist (lang langs)
    (let* ((path (or (cdr (assoc lang wandless-frequency-alist))
                     (user-error "wandless: no frequency list known for %s" lang)))
           (url (concat wandless-frequency-base-url path))
           (file (wandless--freq-file lang)))
      (message "wandless: GET %s -> %s" url (abbreviate-file-name file))
      (let ((tmp (wandless--fetch url file)))
        (rename-file tmp file t))
      (message "wandless: saved %s (%s)" (abbreviate-file-name file)
               (file-size-human-readable (file-attribute-size (file-attributes file))))
      (remhash lang wandless--freq-tables))))

(provide 'wandless)
;;; wandless.el ends here
