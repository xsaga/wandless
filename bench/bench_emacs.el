;;; bench_emacs.el --- Emacs-side benchmark harness for wandless -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'json)

(defun bench--now ()
  (float-time))

(defun bench--median (xs)
  (let ((s (sort (copy-sequence xs) #'<)))
    (nth (/ (length s) 2) s)))

(defun bench--percentile (sorted p)
  (let* ((n (length sorted))
         (idx (min (1- n) (max 0 (floor (* p (1- n)))))))
    (nth idx sorted)))

;;;; Experiment 5: Lifecycle (compile, cache size, cache load, lazy index+freq init)

(defun bench-lifecycle (dict-dir dict-name compile-runs load-runs)
  "Measure compile time, cache size, cache load time, and lazy index+freq init time."
  (setq wandless-directory dict-dir)
  (let ((cache-file (expand-file-name (concat dict-name ".wandless") dict-dir))
        (compile-times nil)
        (load-times nil)
        (lazy-times nil)
        (cache-bytes 0))
    (dotimes (_ compile-runs)
      (when (file-exists-p cache-file) (delete-file cache-file))
      (clrhash wandless--loaded)
      (garbage-collect)
      (let ((t0 (bench--now)))
        (wandless--compile dict-name)
        (push (- (bench--now) t0) compile-times)))
    (setq cache-bytes (or (file-attribute-size (file-attributes cache-file)) 0))
    (dotimes (_ load-runs)
      (clrhash wandless--loaded)
      (garbage-collect)
      (let ((t0 (bench--now)))
        (let ((d (wandless--read-cache dict-name)))
          (push (* 1000.0 (- (bench--now) t0)) load-times)
          (puthash dict-name d wandless--loaded))))
    ;; Measure first-suggestion lazy init: building dict-index + loading freq-table
    (let ((d (gethash dict-name wandless--loaded))
          (lang (substring dict-name 0 (min 2 (length dict-name)))))
      (dotimes (_ load-runs)
        (setf (wandless--dict-index-cache d) nil)
        (clrhash wandless--freq-tables)
        (garbage-collect)
        (let ((t0 (bench--now)))
          (wandless--dict-index d)
          (wandless--freq-table lang)
          (push (* 1000.0 (- (bench--now) t0)) lazy-times))))
    (princ (json-encode
            `((dict . ,dict-name)
              (compile_s_median . ,(bench--median compile-times))
              (cache_bytes . ,cache-bytes)
              (load_ms_median . ,(bench--median load-times))
              (lazy_init_ms_median . ,(bench--median lazy-times)))))
    (princ "\n")))

;;;; Experiments 1 & 2: Suggestion accuracy output & warm latency distribution

(defun bench-eval-dataset (dict-dir dict-name words-file out-file freq-weight runs)
  "Warm up wandless on DICT-NAME, then time batch & per-word latency on WORDS-FILE.
If OUT-FILE is non-nil, write ispell -a output for accuracy scoring."
  (setq wandless-directory dict-dir
        wandless-frequency-weight freq-weight)
  (wandless--setup-engine dict-name "/nonexistent-personal-dict")
  ;; Warmup miss forces lazy dict-index + freq-table initialization before timing.
  (wandless-process-input "^zzzzqqqq\n")
  (let* ((input (with-temp-buffer
                  (insert-file-contents words-file)
                  (buffer-string)))
         (lines (split-string input "\n" t))
         (nwords (length lines))
         (batch-ms-list nil)
         (per-word-ms nil)
         (last-output nil))
    (dotimes (_ runs)
      (clrhash wandless--cache)
      (garbage-collect)
      (let ((t0 (bench--now)))
        (setq last-output (wandless-process-input input))
        (push (* 1000.0 (- (bench--now) t0)) batch-ms-list)))
    (when out-file
      (with-temp-file out-file
        (insert "@(#) International Ispell Version 3.1.20 (wandless)\n")
        (insert last-output)))
    ;; Per-word latency distribution (cleared cache before pass)
    (clrhash wandless--cache)
    (garbage-collect)
    (dolist (line lines)
      (let ((t0 (bench--now)))
        (wandless-process-input (concat line "\n"))
        (push (* 1000.0 (- (bench--now) t0)) per-word-ms)))
    (setq per-word-ms (sort per-word-ms #'<))
    (let* ((med-total (bench--median batch-ms-list))
           (med-per-word (/ med-total (max 1 nwords))))
      (princ (json-encode
              `((nwords . ,nwords)
                (freq_weight . ,freq-weight)
                (total_ms_median . ,med-total)
                (ms_per_word_median . ,med-per-word)
                (p50_ms . ,(bench--percentile per-word-ms 0.50))
                (p95_ms . ,(bench--percentile per-word-ms 0.95))
                (p99_ms . ,(bench--percentile per-word-ms 0.99))
                (max_ms . ,(car (last per-word-ms))))))
      (princ "\n"))))

;;;; Experiment 3: Valid-word checking throughput (prose scanning)

(defun bench-valid-throughput (dict-dir tutorial-rel dict-name runs)
  "Measure `wandless-valid-p' throughput on TUTORIAL-REL (full doc scan & unique cold)."
  (setq wandless-directory dict-dir)
  (wandless--setup-engine dict-name "/nonexistent-personal-dict")
  (let* ((tut (expand-file-name tutorial-rel data-directory))
         (text (with-temp-buffer (insert-file-contents tut) (buffer-string)))
         (words (mapcar #'car (wandless--words-in text)))
         (unique (let ((seen (make-hash-table :test 'equal)) out)
                   (dolist (w words)
                     (unless (gethash w seen)
                       (puthash w t seen)
                       (push w out)))
                   (nreverse out)))
         (n-all (length words))
         (n-uniq (length unique))
         (doc-times nil)
         (uniq-times nil)
         (invalid 0))
    ;; Full document scan (session cache cleared before each doc, active during doc)
    (dotimes (_ runs)
      (clrhash wandless--cache)
      (garbage-collect)
      (setq invalid 0)
      (let ((t0 (bench--now)))
        (dolist (w words)
          (unless (wandless-valid-p w)
            (setq invalid (1+ invalid))))
        (push (* 1000.0 (- (bench--now) t0)) doc-times)))
    ;; Unique words cold (zero cache hits)
    (dotimes (_ runs)
      (clrhash wandless--cache)
      (garbage-collect)
      (let ((t0 (bench--now)))
        (dolist (w unique)
          (wandless-valid-p w))
        (push (* 1000.0 (- (bench--now) t0)) uniq-times)))
    (let ((doc-med (bench--median doc-times))
          (uniq-med (bench--median uniq-times)))
      (princ (json-encode
              `((tutorial . ,tutorial-rel)
                (dict . ,dict-name)
                (total_words . ,n-all)
                (unique_words . ,n-uniq)
                (invalid_words . ,invalid)
                (doc_ms_median . ,doc-med)
                (doc_us_per_word . ,(* 1000.0 (/ doc-med (max 1 n-all))))
                (unique_ms_median . ,uniq-med)
                (unique_us_per_word . ,(* 1000.0 (/ uniq-med (max 1 n-uniq)))))))
      (princ "\n"))))

;;;; Experiment 4: End-to-end Emacs flyspell-buffer

(defun bench-flyspell (dict-dir tutorial-rel dict-name checker runs)
  "Benchmark `flyspell-buffer' on TUTORIAL-REL with CHECKER (`aspell', `hunspell' or `wandless')."
  (require 'flyspell)
  (let* ((tut (expand-file-name tutorial-rel data-directory))
         (flyspell-issue-message-flag nil)
         (flyspell-issue-welcome-flag nil)
         (ispell-silently-savep t))
    (pcase checker
      ('wandless
       (setq wandless-directory dict-dir
             ispell-dictionary dict-name
             ispell-personal-dictionary "/nonexistent-personal-dict")
       (wandless-mode 1))
      ('hunspell
       (setenv "DICPATH" (directory-file-name dict-dir))
       (setq ispell-program-name "hunspell"
             ispell-dictionary dict-name
             ispell-local-dictionary-alist
             (list (list dict-name "[[:alpha:]]" "[^[:alpha:]]" "[']" nil
                         (list "-d" (expand-file-name dict-name dict-dir) "-i" "utf-8")
                         nil 'utf-8))
             ispell-personal-dictionary "/nonexistent-personal-dict"))
      (_
       (setq ispell-program-name "aspell"
             ispell-dictionary (if (string-prefix-p "es" dict-name) "castellano" "english")
             ispell-personal-dictionary "/nonexistent-personal-dict")))
    (with-temp-buffer
      (insert-file-contents tut)
      (goto-char (point-min))
      ;; Warmup run (loads dictionary / initializes process)
      (flyspell-buffer)
      (let ((marks (cl-count-if (lambda (ov) (overlay-get ov 'flyspell-overlay))
                                (overlays-in (point-min) (point-max))))
            (uncached-ms nil)
            (cached-ms nil))
        ;; Uncached pass (wandless--cache cleared before each run)
        (dotimes (_ runs)
          (when (eq checker 'wandless) (clrhash wandless--cache))
          (garbage-collect)
          (let ((t0 (bench--now)))
            (flyspell-buffer)
            (push (* 1000.0 (- (bench--now) t0)) uncached-ms)))
        ;; Cached re-scan pass (wandless--cache left hot from previous run)
        (dotimes (_ runs)
          (garbage-collect)
          (let ((t0 (bench--now)))
            (flyspell-buffer)
            (push (* 1000.0 (- (bench--now) t0)) cached-ms)))
        (princ (json-encode
                `((tutorial . ,tutorial-rel)
                  (checker . ,(symbol-name checker))
                  (marks . ,marks)
                  (uncached_ms_median . ,(bench--median uncached-ms))
                  (cached_ms_median . ,(bench--median cached-ms)))))
        (princ "\n")))
    (when (eq checker 'wandless)
      (wandless-mode -1))
    (ispell-kill-ispell t)))

;;;; Experiment 6: Deterministic ELP profiling (separate from timed runs)

(defun bench--run-elp (fns label thunk)
  "Instrument FNS with ELP, run THUNK, and return JSON-friendly breakdown."
  (require 'elp)
  (elp-restore-all)
  (setq elp-function-list fns)
  (elp-instrument-list)
  (unwind-protect
      (progn
        (garbage-collect)
        (funcall thunk)
        (let (rows)
          (dolist (fn fns)
            (let ((info (get fn 'elp-info)))
              (when (and info (> (aref info 0) 0))
                (let* ((calls (aref info 0))
                       (tot (* 1000.0 (aref info 1)))
                       (avg (* 1000.0 (/ tot (max 1 calls)))))
                  (push `((fn . ,(symbol-name fn))
                          (calls . ,calls)
                          (total_ms . ,tot)
                          (avg_us . ,avg))
                        rows)))))
          (setq rows (sort rows (lambda (a b)
                                  (> (alist-get 'total_ms a)
                                     (alist-get 'total_ms b)))))
          `((label . ,label) (rows . ,(vconcat rows)))))
    (elp-restore-all)))

(defun bench-profile-suggest (dict-dir dict-name words-file)
  "Profile `wandless-suggest' on WORDS-FILE with Bloom pass-rate & ELP."
  (setq wandless-directory dict-dir
        wandless-frequency-weight 0.8)
  (wandless--setup-engine dict-name "/nonexistent-personal-dict")
  (wandless-process-input "^zzzzqqqq\n")
  (clrhash wandless--cache)
  (let* ((input (with-temp-buffer (insert-file-contents words-file) (buffer-string)))
         (maybe-calls 0)
         (maybe-pass 0)
         (adv-maybe (lambda (orig &rest args)
                      (setq maybe-calls (1+ maybe-calls))
                      (let ((res (apply orig args)))
                        (when res (setq maybe-pass (1+ maybe-pass)))
                        res))))
    (advice-add 'wandless--maybe-valid-p :around adv-maybe)
    (unwind-protect
        (wandless-process-input input)
      (advice-remove 'wandless--maybe-valid-p adv-maybe))
    (clrhash wandless--cache)
    (let ((elp (bench--run-elp
                '(wandless-suggest
                  wandless--map-candidates
                  wandless--rep-candidates
                  wandless--confusion-candidates
                  wandless--map-single
                  wandless--near-forms
                  wandless--forms
                  wandless--prefix-distance
                  wandless--wdist
                  wandless--maybe-valid-p
                  wandless-valid-p
                  wandless--sfx-check
                  wandless--pfx-check
                  wandless--sfx2-check
                  wandless--nosuggest-p
                  wandless--freq-score
                  wandless--try-chars
                  wandless--map-groups
                  wandless--equiv-table)
                (format "%s suggest" dict-name)
                (lambda () (wandless-process-input input)))))
      (princ (json-encode
              `((dict . ,dict-name)
                (bloom_calls . ,maybe-calls)
                (bloom_pass . ,maybe-pass)
                (bloom_pass_pct . ,(if (> maybe-calls 0)
                                       (* 100.0 (/ (float maybe-pass) maybe-calls))
                                     0.0))
                (elp . ,elp))))
      (princ "\n"))))

(defun bench-profile-compile (dict-dir dict-name)
  "Profile `wandless--compile' on DICT-NAME with ELP."
  (setq wandless-directory dict-dir)
  (clrhash wandless--loaded)
  (let ((elp (bench--run-elp
              '(wandless--compile
                wandless--parse-dict
                wandless--load-aff
                wandless--load-dic
                wandless--build-bloom
                wandless--dict-index
                wandless--forms
                wandless--write-cache)
              (format "%s compile" dict-name)
              (lambda () (wandless--compile dict-name)))))
    (princ (json-encode `((dict . ,dict-name) (elp . ,elp))))
    (princ "\n")))

;;; bench_emacs.el ends here
