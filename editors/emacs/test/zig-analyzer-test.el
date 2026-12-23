;;; zig-analyzer-test.el --- tests for zig-analyzer.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Run from editors/emacs:
;;
;;     emacs -Q --batch -L . -l test/zig-analyzer-test.el \
;;       -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'zig-analyzer)

(declare-function zig-mode "zig-mode" ())
(declare-function zig-ts-mode "zig-ts-mode" ())

;; `zig-mode' and `zig-ts-mode' are not dependencies of the package.  Define
;; minimal modes for the tests that use them.
(unless (fboundp 'zig-mode)
  (define-derived-mode zig-mode prog-mode "Zig"))
(unless (fboundp 'zig-ts-mode)
  (define-derived-mode zig-ts-mode prog-mode "Zig TS"))

(ert-deftest zig-analyzer-server-program ()
  (let ((zig-analyzer-executable "/opt/zig-analyzer")
        (zig-analyzer-settings nil))
    (should (equal (zig-analyzer--server-program)
                   '((zig-mode zig-ts-mode) "/opt/zig-analyzer"))))
  (let ((zig-analyzer-executable "zig-analyzer")
        (zig-analyzer-settings '(:build (:args ["-Dfoo"]))))
    (should (equal (zig-analyzer--server-program)
                   '((zig-mode zig-ts-mode) "zig-analyzer"
                     :initializationOptions (:build (:args ["-Dfoo"])))))))

(ert-deftest zig-analyzer-setup-registers-and-replaces ()
  (let ((eglot-server-programs '(((zig-mode zig-ts-mode) . ("zls"))))
        (zig-analyzer-client 'eglot)
        (zig-analyzer-executable "zig-analyzer")
        (zig-analyzer-settings nil)
        (zig-analyzer--registered-program nil)
        (zig-analyzer--registered-client nil)
        (zig-analyzer--lsp-setting-paths nil))
    (zig-analyzer-setup)
    (should (equal (car eglot-server-programs)
                   '((zig-mode zig-ts-mode) "zig-analyzer")))
    (should (equal (cdr eglot-server-programs)
                   '(((zig-mode zig-ts-mode) . ("zls")))))
    (let ((zig-analyzer-settings '(:build (:args ["-Dfoo"]))))
      (zig-analyzer-setup)
      (should (equal (car eglot-server-programs)
                     '((zig-mode zig-ts-mode) "zig-analyzer"
                       :initializationOptions (:build (:args ["-Dfoo"])))))
      (should (= 1 (seq-count (lambda (entry)
                                (equal (cadr entry) "zig-analyzer"))
                              eglot-server-programs))))))

(ert-deftest zig-analyzer-settings-paths ()
  (should (equal (zig-analyzer--settings-paths
                  '(:build (:args ["-Dfoo"] :enable :json-false)
                    :inlay_hints (:types :json-false)
                    :zig (:path "/opt/zig"))
                  "zig-analyzer")
                 '(("zig-analyzer.build.args" . ["-Dfoo"])
                   ("zig-analyzer.build.enable" . :json-false)
                   ("zig-analyzer.inlay_hints.types" . :json-false)
                   ("zig-analyzer.zig.path" . "/opt/zig")))))

(ert-deftest zig-analyzer-workspace-configuration ()
  (should (equal (zig-analyzer--workspace-configuration
                  nil '(:build (:args ["-Dfoo"])))
                 '(:zig-analyzer (:build (:args ["-Dfoo"])))))
  (should (equal (zig-analyzer--workspace-configuration
                  '(:other 1 :zig-analyzer (:old t))
                  '(:new t))
                 '(:other 1 :zig-analyzer (:new t))))
  (should (equal (zig-analyzer--workspace-configuration
                  '(:other 1 :zig-analyzer (:old t))
                  nil)
                 '(:other 1)))
  (should (equal (zig-analyzer--without-workspace-configuration
                  '(:other 1 :zig-analyzer (:x t)))
                 '(:other 1))))

(ert-deftest zig-analyzer-project-root ()
  (let* ((dir (file-truename (make-temp-file "zig-analyzer-project-" t)))
         (src (expand-file-name "src" dir)))
    (unwind-protect
        (progn
          (make-directory src)
          (with-temp-file (expand-file-name "build.zig" dir)
            (insert "pub fn build() void {}\n"))
          (with-temp-buffer
            (zig-mode)
            (should (equal (cdr (zig-analyzer--project src))
                           (expand-file-name dir))))
          (with-temp-buffer
            (fundamental-mode)
            (should-not (zig-analyzer--project src)))
          (delete-file (expand-file-name "build.zig" dir))
          (make-directory (expand-file-name ".git" dir))
          (with-temp-buffer
            (zig-mode)
            (should (equal (cdr (zig-analyzer--project src))
                           (expand-file-name dir))))
          ;; A differently cased name is not a project marker, even on a
          ;; case-insensitive file system.
          (delete-directory (expand-file-name ".git" dir))
          (with-temp-file (expand-file-name "src/Build.zig" dir)
            (insert "pub const name = \"Build\";\n"))
          (with-temp-buffer
            (zig-mode)
            (should-not (zig-analyzer--project src))
            (should-not (zig-analyzer--project-marker-p src))))
      (delete-directory dir t))))

(ert-deftest zig-analyzer-installed-release ()
  (let* ((dir (file-truename (make-temp-file "zig-analyzer-install-" t)))
         (release "zig-analyzer-v1.2.3-x86_64-linux-ReleaseSafe")
         (zig-analyzer-install-directory dir)
         (exe (expand-file-name
               (concat release "/" (zig-analyzer--executable-name)) dir)))
    (unwind-protect
        (progn
          (should-not (zig-analyzer-installed))
          (let ((zig-analyzer-executable nil))
            (should (equal (zig-analyzer--command) "zig-analyzer")))
          (make-directory (file-name-directory exe) t)
          (with-temp-file exe
            (insert "#!/bin/sh\n"))
          (set-file-modes exe #o755)
          (with-temp-file (expand-file-name "current" dir)
            (insert release "\n"))
          (should (equal (zig-analyzer-installed) (cons exe release)))
          (let ((zig-analyzer-executable nil)
                (zig-analyzer-settings nil))
            (should (equal (zig-analyzer--command) exe))
            (should (equal (zig-analyzer--server-program)
                           (list '(zig-mode zig-ts-mode) exe))))
          (let ((zig-analyzer-executable "/opt/zig-analyzer"))
            (should (equal (zig-analyzer--command) "/opt/zig-analyzer")))
          (delete-file (expand-file-name "current" dir))
          (should-not (zig-analyzer-installed)))
      (delete-directory dir t))))

(ert-deftest zig-analyzer-target ()
  (let ((target (zig-analyzer--target)))
    (when target
      (should (string-match-p
               "\\`\\(x86_64\\|aarch64\\)-\\(linux\\|macos\\|windows\\)\\'"
               target)))))

(ert-deftest zig-analyzer-mode-registers-and-unregisters ()
  (let ((eglot-server-programs nil)
        (project-find-functions nil)
        (zig-mode-hook (list #'lsp-deferred))
        (zig-ts-mode-hook nil)
        (zig-analyzer-client 'eglot)
        (zig-analyzer-executable "zig-analyzer")
        (zig-analyzer-settings nil)
        (zig-analyzer--registered-program nil)
        (zig-analyzer--registered-client nil)
        (zig-analyzer--lsp-setting-paths nil)
        (zig-analyzer--installed-hooks nil))
    (unwind-protect
        (progn
          (zig-analyzer-mode 1)
          (should zig-analyzer-mode)
          (should (memq #'eglot-ensure zig-mode-hook))
          (should (memq #'eglot-ensure zig-ts-mode-hook))
          (should (memq #'lsp-deferred zig-mode-hook))
          (should (equal (car eglot-server-programs)
                         '((zig-mode zig-ts-mode) "zig-analyzer")))
          (should (memq #'zig-analyzer--project project-find-functions))
          (zig-analyzer-mode -1)
          (should-not zig-analyzer-mode)
          (should-not (memq #'eglot-ensure zig-mode-hook))
          (should-not (memq #'eglot-ensure zig-ts-mode-hook))
          (should (memq #'lsp-deferred zig-mode-hook))
          (should-not (memq #'zig-analyzer--project project-find-functions))
          (should-not eglot-server-programs))
      (zig-analyzer-mode -1))))

(when (require 'lsp-mode nil t)
  (ert-deftest zig-analyzer-lsp-mode-setup-and-unregister ()
    (let ((eglot-server-programs nil)
          (project-find-functions nil)
          (zig-mode-hook (list #'eglot-ensure))
          (zig-ts-mode-hook nil)
          (zig-analyzer-client 'lsp-mode)
          (zig-analyzer-executable "zig-analyzer")
          (zig-analyzer-settings '(:build (:args ["-Dfoo"])
                                    :inlay_hints (:types :json-false)))
          (zig-analyzer--registered-program nil)
          (zig-analyzer--registered-client nil)
          (zig-analyzer--lsp-setting-paths nil)
          (zig-analyzer--installed-hooks nil)
          (lsp-auto-register-remote-clients t))
      (unwind-protect
          (progn
            (zig-analyzer-mode 1)
            (should zig-analyzer-mode)
            (let ((client (gethash 'zig-analyzer lsp-clients)))
              (should client)
              (should (eq (lsp--client-server-id client) 'zig-analyzer))
              (should (equal (lsp--client-major-modes client)
                             '(zig-mode zig-ts-mode)))
              (should (> (lsp--client-priority client) -1)))
            (should (gethash 'zig-analyzer-tramp lsp-clients))
            (should (memq #'lsp-deferred zig-mode-hook))
            (should (memq #'lsp-deferred zig-ts-mode-hook))
            (should (memq #'eglot-ensure zig-mode-hook))
            (should (memq #'zig-analyzer--project project-find-functions))
            (should-not eglot-server-programs)
            (let ((entry (gethash "zig-analyzer.build.args" lsp-client-settings)))
              (should entry)
              (should (equal (funcall (car entry)) ["-Dfoo"])))
            (let ((section (lsp-configuration-section "zig-analyzer")))
              (should (equal (gethash "args"
                                      (gethash "build"
                                               (gethash "zig-analyzer" section)))
                             ["-Dfoo"]))
              (should (eq (gethash "types"
                                   (gethash "inlay_hints"
                                            (gethash "zig-analyzer" section)))
                          :json-false)))
            (let ((client (make-lsp-client :server-id 'zig-analyzer-tramp))
                  (workspaces nil))
              (cl-letf (((symbol-function 'lsp-workspaces)
                         (lambda ()
                           (list (make-lsp--workspace :client client)))))
                (should (eq (lsp--client-server-id
                             (lsp--workspace-client (zig-analyzer--lsp-workspace)))
                            'zig-analyzer-tramp))))
            (zig-analyzer-mode -1)
            (should-not zig-analyzer-mode)
            (should-not (gethash 'zig-analyzer lsp-clients))
            (should-not (gethash 'zig-analyzer-tramp lsp-clients))
            (should-not (gethash "zig-analyzer.build.args" lsp-client-settings))
            (should-not (memq #'lsp-deferred zig-mode-hook))
            (should-not (memq #'lsp-deferred zig-ts-mode-hook))
            (should (memq #'eglot-ensure zig-mode-hook))
            (should-not (memq #'zig-analyzer--project project-find-functions)))
        (zig-analyzer-mode -1))))

  (ert-deftest zig-analyzer-mode-installs-hooks-before-zig-modes-load ()
    (let ((eglot-server-programs nil)
          (project-find-functions nil)
          (zig-analyzer--hooks '(zig-analyzer-test-unbound-mode-hook))
          (zig-analyzer-client 'eglot)
          (zig-analyzer-executable "zig-analyzer")
          (zig-analyzer-settings nil)
          (zig-analyzer--registered-program nil)
          (zig-analyzer--registered-client nil)
          (zig-analyzer--lsp-setting-paths nil)
          (zig-analyzer--installed-hooks nil))
      (unwind-protect
          (progn
            (should-not (boundp 'zig-analyzer-test-unbound-mode-hook))
            (zig-analyzer-mode 1)
            (should (memq #'eglot-ensure
                          (symbol-value 'zig-analyzer-test-unbound-mode-hook)))
            (zig-analyzer-mode -1)
            (should-not (memq #'eglot-ensure
                              (symbol-value 'zig-analyzer-test-unbound-mode-hook))))
        (zig-analyzer-mode -1)
        (when (boundp 'zig-analyzer-test-unbound-mode-hook)
          (makunbound 'zig-analyzer-test-unbound-mode-hook)))))

  (ert-deftest zig-analyzer-switching-clients-replaces-startup-hook ()
    (let ((eglot-server-programs nil)
          (project-find-functions nil)
          (zig-mode-hook nil)
          (zig-ts-mode-hook nil)
          (zig-analyzer-client 'eglot)
          (zig-analyzer-executable "zig-analyzer")
          (zig-analyzer-settings nil)
          (zig-analyzer--registered-program nil)
          (zig-analyzer--registered-client nil)
          (zig-analyzer--lsp-setting-paths nil)
          (zig-analyzer--installed-hooks nil))
      (unwind-protect
          (progn
            (zig-analyzer-mode 1)
            (should (memq #'eglot-ensure zig-mode-hook))
            (should-not (memq #'lsp-deferred zig-mode-hook))
            (let ((zig-analyzer-client 'lsp-mode))
              (zig-analyzer-setup))
            (should-not (memq #'eglot-ensure zig-mode-hook))
            (should (memq #'lsp-deferred zig-mode-hook))
            (should (gethash 'zig-analyzer lsp-clients))
            (should-not eglot-server-programs)
            (let ((zig-analyzer-client 'eglot))
              (zig-analyzer-setup))
            (should (memq #'eglot-ensure zig-mode-hook))
            (should-not (memq #'lsp-deferred zig-mode-hook))
            (should-not (gethash 'zig-analyzer lsp-clients))
            (should eglot-server-programs))
        (zig-analyzer-mode -1))))

  (ert-deftest zig-analyzer-lsp-request-uses-its-workspace ()
    (cl-letf (((symbol-function 'zig-analyzer--lsp-workspace)
               (lambda () 'workspace))
              ((symbol-function 'lsp-request)
               (lambda (method params &rest _)
                 (list method params lsp--cur-workspace))))
      (should (equal (zig-analyzer--request :zig-analyzer/status '(:a 1))
                     '("zig-analyzer/status" (:a 1) workspace))))))

(defun zig-analyzer-test--view (kind result &optional source)
  "Return the view buffer of RESULT for the request KIND."
  (cl-letf (((symbol-function 'jsonrpc-request) (lambda (&rest _) result)))
    (zig-analyzer--view-open 'server kind "test" nil source)))

(defun zig-analyzer-test--line-target (buffer text)
  "Return the target of the first line of BUFFER that contains TEXT."
  (with-current-buffer buffer
    (goto-char (point-min))
    (should (search-forward text nil t))
    (get-text-property (line-beginning-position) 'zig-analyzer-target)))

(ert-deftest zig-analyzer-view-file-status ()
  (let* ((default-directory "/work/app/")
         (buffer (zig-analyzer-test--view
                  'fileStatus
                  '(:path "/work/app/src/main.zig" :origin "workspace" :context "project"
                    :open t :modules ["/work/app/src/main.zig" "std" ""]
                    :projects [(:root "/work/app" :last_build nil)]
                    :single_file_roots []))))
    (with-current-buffer buffer
      (should (derived-mode-p 'zig-analyzer-view-mode))
      (should (equal (buffer-string)
                     (concat "File               src/main.zig\n"
                             "Origin             workspace\n"
                             "Context            project\n"
                             "Open               yes\n"
                             "Modules            src/main.zig\n"
                             "                   std\n"
                             "                   (generated, path not known yet)\n"
                             "Projects           /work/app  no build yet\n"
                             "Single-file roots  none\n")))
      (should (eq (get-text-property 1 'font-lock-face) 'font-lock-keyword-face)))
    (should (equal (zig-analyzer-test--line-target buffer "File")
                   '(:file "/work/app/src/main.zig")))
    (should-not (zig-analyzer-test--line-target buffer "std"))))

(ert-deftest zig-analyzer-view-module-graph ()
  (let* ((default-directory "/work/app/")
         (buffer (zig-analyzer-test--view
                  'moduleGraph
                  '(:std_root "/zig/lib/std"
                    :modules [(:root "/work/app/src/main.zig" :builtin nil :files 2
                               :imports [(:name "std" :module 4294967295)
                                         (:name "lib" :module 1)])
                              (:root "/work/app/src/lib.zig" :files 1 :imports [])]))))
    (with-current-buffer buffer
      (should (string-match-p "^\\[0\\] src/main\\.zig  2 files$" (buffer-string)))
      (should (string-match-p "^    import lib → \\[1\\] src/lib\\.zig$" (buffer-string)))
      (should (string-match-p "^    import std → std$" (buffer-string)))
      (should (string-match-p "^\\[1\\] src/lib\\.zig  1 file$" (buffer-string)))
      ;; An import leads to the line of its module
      (goto-char (point-min))
      (search-forward "import lib")
      (zig-analyzer-view-follow)
      (should (looking-at-p "\\[1\\] src/lib\\.zig")))))

(ert-deftest zig-analyzer-view-packages ()
  (let* ((default-directory "/work/app/")
         (buffer (zig-analyzer-test--view
                  'packages
                  '(:projects
                    [(:root "/work/app" :manifest "/work/app/build.zig.zon" :name "app"
                      :version "0.1.0" :fingerprint "0x1" :minimum_zig_version nil
                      :paths [""] :parse_error nil
                      :dependencies
                      [(:name "zlib" :kind "url" :url "https://example.com/z.tar.gz"
                        :hash "z-1" :lazy :json-false :exists t :root "/cache/z"
                        :manifest nil :build_zig "/cache/z/build.zig")
                       (:name "local" :kind "path" :path "../local" :hash nil
                        :lazy nil :exists :json-false)])]))))
    (with-current-buffer buffer
      (should (string-match-p "^Name                 app$" (buffer-string)))
      (should (string-match-p "^Minimum Zig version  none$" (buffer-string)))
      (should (string-match-p "^Paths                \\[every file\\]$" (buffer-string)))
      (should (string-match-p "^Dependencies \\[2\\]:$" (buffer-string)))
      (should (string-match-p
               "^  Dependency  Kind  Source                        Hash  Lazy  State$"
               (buffer-string)))
      (should (string-match-p
               "^  zlib        url   https://example.com/z.tar.gz  z-1   no    present$"
               (buffer-string)))
      (should (string-match-p
               "^  local       path  \\.\\./local                      -     -     missing$"
               (buffer-string))))
    (should (equal (zig-analyzer-test--line-target buffer "  zlib")
                   '(:file "/cache/z/build.zig")))
    (should-not (zig-analyzer-test--line-target buffer "  local")))
  (with-current-buffer (zig-analyzer-test--view 'packages '(:projects []))
    (should (equal (buffer-string) "No workspace root has a build.zig.zon\n"))))

(ert-deftest zig-analyzer-view-status ()
  (with-current-buffer
      (zig-analyzer-test--view
       'status
       '(:version "0.8.0" :revision 3 :files 10 :writes 2 :deep_verifications 0
         :max_rss_kb 2048 :heap_bytes 0 :intern_pool_items 5 :intern_pool_bytes 1536
         :incomplete_causes (:cycle 1 :stack 0) :allocator nil
         :queries [(:name "b" :executions 1 :hits 0 :cutoffs 0 :total_ms 1.5 :self_ms 1.0
                    :max_ms 1.5 :memos 1 :keys 1 :bytes 10 :deps 0 :incomplete 0)
                   (:name "a" :executions 12 :hits 3 :cutoffs 1 :total_ms 20.0 :self_ms 2.0
                    :max_ms 9.25 :memos 2 :keys 2 :bytes 4096 :deps 7 :incomplete 0)]))
    (should (string-match-p "^Max RSS             2\\.0 MiB$" (buffer-string)))
    (should (string-match-p "^Heap                not counted$" (buffer-string)))
    (should (string-match-p "^InternPool          5 items, 1\\.5 KiB$" (buffer-string)))
    (should (string-match-p
             "^Incomplete          1 by cycles, 0 by stack depth, 0 by unavailable tools$"
             (buffer-string)))
    ;; Sorted by total time; numeric columns are aligned to the right
    (should (string-match-p
             (concat "^  Query  Runs  Hits  Cutoffs  Total ms  Self ms  Max ms  Memos  Keys    Bytes  Deps  Incomplete\n"
                     "  a        12     3        1     20\\.00     2\\.00    9\\.25      2     2  4\\.0 KiB     7           0\n"
                     "  b         1     0        0      1\\.50     1\\.00    1\\.50      1     1     10 B     0           0$")
             (buffer-string)))))

(defconst zig-analyzer-test--health
  '(:level "error" :summary "project /work/app failed to configure"
    :server (:version "0.8.0" :built_with_zig "0.16.0" :log_file nil)
    :zig (:path "/usr/bin/zig" :version "0.16.0" :lib_dir "/usr/lib/zig"
          :matches_build :json-false :supported t :error nil)
    :projects [(:root "/work/app" :sub_project nil :state "failed"
                :reason "no step named test" :source_files 12
                :last_build (:at_ms 1700000000000 :files 1 :diagnostics 3))
               (:root "/work/dep" :sub_project t :state "loading" :reason nil
                :source_files nil :last_build nil)]
    :problems [(:severity "error" :source "project" :project "/work/app"
                :message "no step named test")]
    :warnings [(:at_ms 1700000000000 :source "zig" :message "zig is old")]
    :report "zig-analyzer 0.8.0\nHealth: error")
  "A health result with a failed project.")

(defun zig-analyzer-test--status-view (health)
  "Return the status view with the health answer HEALTH, a plist or an error."
  (cl-letf (((symbol-function 'jsonrpc-request)
             (lambda (_server method &rest _)
               (pcase method
                 (:zig-analyzer/health
                  (if (stringp health) (error "%s" health) health))
                 (_ '(:version "0.8.0" :revision 3 :files 10 :writes 2
                      :deep_verifications 0 :max_rss_kb 0 :heap_bytes 0
                      :intern_pool_items 0 :intern_pool_bytes 0 :queries []))))))
    (zig-analyzer--view-open 'server 'status "test" nil)))

(ert-deftest zig-analyzer-view-status-health ()
  (with-current-buffer (zig-analyzer-test--status-view zig-analyzer-test--health)
    (let ((text (buffer-string)))
      (should (string-prefix-p "Health\n" text))
      (should (string-match-p "^  Status  +error: project /work/app failed to configure$" text))
      (should (string-match-p "^  Server  +0\\.8\\.0 (built with zig 0\\.16\\.0)$" text))
      (should (string-match-p
               "^  Zig  +0\\.16\\.0 (differs from the version built with), /usr/bin/zig, lib /usr/lib/zig$"
               text))
      (should (string-match-p "^  Log file  +none (stderr only)$" text))
      (should (string-match-p
               "^  /work/app  failed: no step named test, 12 source files, last build 2023-11-14 22:13:20 UTC with 3 diagnostics in 1 files$"
               text))
      (should (string-match-p "^  /work/dep  loading (sub-project)$" text))
      (should (string-match-p "^  error (project /work/app): no step named test$" text))
      (should (string-match-p "^  2023-11-14 22:13:20 UTC (zig): zig is old$" text))
      ;; The statistics come after the health
      (should (< (string-match "^Performance$" text) (string-match "^Version " text))))
    (should (equal (zig-analyzer-test--line-target (current-buffer) "/work/dep")
                   '(:file "/work/dep")))))

(ert-deftest zig-analyzer-view-status-without-health ()
  ;; A server without the request still shows its statistics
  (with-current-buffer (zig-analyzer-test--status-view "Method not found")
    (let ((text (buffer-string)))
      (should (string-match-p "^Health not available: Method not found$" text))
      (should (string-match-p "^Version  +0\\.8\\.0$" text)))))

(ert-deftest zig-analyzer-copy-health-report ()
  (let ((kill-ring nil))
    (cl-letf (((symbol-function 'zig-analyzer--client-target) (lambda () 'server))
              ((symbol-function 'jsonrpc-request)
               (lambda (&rest _) zig-analyzer-test--health))
              ((symbol-function 'message) #'ignore))
      (zig-analyzer-copy-health-report))
    (should (equal kill-ring '("zig-analyzer 0.8.0\nHealth: error"))))
  (let ((kill-ring nil))
    (cl-letf (((symbol-function 'zig-analyzer--client-target) (lambda () 'server))
              ((symbol-function 'jsonrpc-request)
               (lambda (&rest _) (error "Method not found"))))
      (should-error (zig-analyzer-copy-health-report) :type 'user-error))
    (should-not kill-ring)))

(ert-deftest zig-analyzer-health-lsp-mode-hash-tables ()
  ;; lsp-mode answers with hash tables; the health view reads them as plists
  (let ((health (make-hash-table :test 'equal))
        (server (make-hash-table :test 'equal)))
    (puthash "summary" "zig 0.16.0, 1 project loaded" health)
    (puthash "level" "ok" health)
    (puthash "report" "the report" health)
    (puthash "version" "0.8.0" server)
    (puthash "server" server health)
    (let ((plist (zig-analyzer--plist-data health)))
      (should (equal (plist-get plist :report) "the report"))
      (should (equal (plist-get (plist-get plist :server) :version) "0.8.0")))))

(ert-deftest zig-analyzer-view-syntax-tree ()
  (let ((source (generate-new-buffer "source.zig")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "const é = 1;\n"))
          (let ((view (zig-analyzer-test--view
                       'syntaxTree
                       "root@0..14\n  var_decl@0..12\n    identifier@6..8 \"é\"\nerror@13: expected expression\n"
                       source)))
            (with-current-buffer view
              (should (equal (buffer-string)
                             (concat "root@0..14\n  var_decl@0..12\n"
                                     "    identifier@6..8 \"é\"\n"
                                     "error@13: expected expression\n")))
              ;; Moving to a line highlights its byte range in the source
              (goto-char (point-min))
              (forward-line 2)
              (zig-analyzer--view-show-range)
              (let ((overlay zig-analyzer--view-overlay))
                (should (eq (overlay-buffer overlay) source))
                (should (equal (with-current-buffer source
                                 (buffer-substring (overlay-start overlay)
                                                   (overlay-end overlay)))
                               "é")))
              (cl-letf (((symbol-function 'pop-to-buffer) #'set-buffer))
                (zig-analyzer-view-follow))
              (should (eq (current-buffer) source))
              (should (looking-at-p "é = 1")))
            (with-current-buffer view
              (kill-buffer view))
            (should-not (with-current-buffer source (overlays-in (point-min) (point-max))))))
      (kill-buffer source))))

(ert-deftest zig-analyzer-view-file-status-unknown-file ()
  (let ((buffer (zig-analyzer-test--view 'fileStatus nil)))
    (with-current-buffer buffer
      (should (equal (buffer-string) "zig-analyzer does not know this file\n")))))

(ert-deftest zig-analyzer-view-quit-clears-range ()
  (let ((source (generate-new-buffer "source.zig")))
    (unwind-protect
        (progn
          (with-current-buffer source (insert "const x = 1;\n"))
          (let ((view (zig-analyzer-test--view 'syntaxTree "root@0..5\n" source)))
            (with-current-buffer view
              (goto-char (point-min))
              (zig-analyzer--view-show-range)
              (should zig-analyzer--view-overlay)
              (cl-letf (((symbol-function 'quit-window) #'ignore))
                (zig-analyzer-view-quit))
              (should-not zig-analyzer--view-overlay)
              (should-not (with-current-buffer source
                            (overlays-in (point-min) (point-max)))))
            (kill-buffer view)))
      (kill-buffer source))))

(ert-deftest zig-analyzer-view-quit-passes-kill-argument ()
  (let ((view (zig-analyzer-test--view 'syntaxTree "root@0..5\n"))
        (seen 'unset))
    (unwind-protect
        (with-current-buffer view
          (cl-letf (((symbol-function 'quit-window)
                     (lambda (&optional kill) (setq seen kill))))
            (zig-analyzer-view-quit t)
            (should (eq seen t))
            (zig-analyzer-view-quit)
            (should-not seen)))
      (kill-buffer view))))

(ert-deftest zig-analyzer-check-for-updates-uses-view-server ()
  (let (seen)
    (cl-letf (((symbol-function 'eglot-current-server) (lambda () nil))
              ((symbol-function 'jsonrpc-running-p) (lambda (_) t))
              ((symbol-function 'zig-analyzer--check-updates)
               (lambda (&rest args) (setq seen (plist-get args :server)))))
      (with-temp-buffer
        (setq zig-analyzer--view-server 'view-server)
        (zig-analyzer-check-for-updates)))
    (should (eq seen 'view-server))))

(ert-deftest zig-analyzer-commands-send-requests ()
  (let ((requests nil)
        (buffer-file-name "/tmp/zig-analyzer-test.zig"))
    (cl-letf (((symbol-function 'zig-analyzer--current-server)
               (lambda () 'server))
              ((symbol-function 'jsonrpc-request)
               (lambda (_server method params &rest _)
                 (push (cons method params) requests)
                 (pcase method
                   (:zig-analyzer/syntaxTree "root@0..0\n")
                   (:zig-analyzer/status '(:max_rss_kb 0 :heap_bytes 0 :intern_pool_items 0
                                           :intern_pool_bytes 0 :queries []))
                   (:zig-analyzer/fileStatus '(:path "/tmp/zig-analyzer-test.zig"))
                   (_ nil))))
              ((symbol-function 'pop-to-buffer) #'identity)
              ((symbol-function 'message) #'ignore))
      (zig-analyzer-status)
      (zig-analyzer-file-status)
      (zig-analyzer-packages)
      (zig-analyzer-syntax-tree)
      (zig-analyzer-module-graph)
      (zig-analyzer-reload-workspace))
    (let* ((sent (nreverse requests))
           (file-status (cdr (nth 2 sent)))
           (uri (plist-get (plist-get file-status :textDocument) :uri)))
      (should (equal (mapcar #'car sent)
                     '(:zig-analyzer/status
                       :zig-analyzer/health
                       :zig-analyzer/fileStatus
                       :zig-analyzer/packages
                       :zig-analyzer/syntaxTree
                       :zig-analyzer/moduleGraph
                       :zig-analyzer/reloadWorkspace)))
      (should (string-match-p "zig-analyzer-test\\.zig\\'" uri)))))

(ert-deftest zig-analyzer-compare-versions ()
  ;; The same table as the other integrations' tests
  (dolist (case '(("v0.2.0" "0.1.2" 1)
                  ("0.1.10" "0.1.9" 1)
                  ("0.1.2" "0.1.2+3.gabc1234" 0)
                  ("v0.1.2" "0.1.2" 0)
                  ("0.1.2" "0.1.2-dev+d8b0905" 1)
                  ("0.1.2-rc.1" "0.1.2" -1)
                  ("0.1.2-alpha" "0.1.2-alpha.1" -1)
                  ("0.1.2-alpha.2" "0.1.2-alpha.10" -1)
                  ("nightly" "0.1.2" nil)))
    (should (equal (list (car case) (cadr case)
                         (zig-analyzer-compare-versions (car case) (cadr case)))
                   case))))

(ert-deftest zig-analyzer-update-check ()
  (let* ((dir (make-temp-file "zig-analyzer-update-" t))
         (url (lambda (name text)
                (let ((file (expand-file-name name dir)))
                  (with-temp-file file (insert text))
                  (concat "file://" file))))
         (newer (funcall url "newer.json" "{\"schema\":1,\"latest\":\"v9.9.9\",\"versions\":[]}\n"))
         (equal (funcall url "equal.json" "{\"schema\":1,\"latest\":\"v0.1.2\",\"versions\":[]}\n"))
         (schema (funcall url "schema.json" "{\"schema\":2,\"latest\":\"v9.9.9\",\"versions\":[]}\n"))
         (invalid (funcall url "invalid.json" "not json\n"))
         (zig-analyzer--update-prompted nil)
         (zig-analyzer--update-checking nil)
         (zig-analyzer-check-updates t)
         (seen nil)
         (run (lambda (&rest args)
                (let (result)
                  (apply #'zig-analyzer--check-updates
                         :version "0.1.2"
                         :notify (lambda (text) (push text seen))
                         :callback (lambda (tag current status)
                                     (setq result (list tag current status)))
                         args)
                  (let ((deadline (+ (float-time) 10)))
                    (while (and (not result) (< (float-time) deadline))
                      (accept-process-output nil 0.05)))
                  result))))
    (unwind-protect
        (progn
          (should (equal (funcall run :url newer) '("v9.9.9" "0.1.2" newer)))
          (should (string-match-p "v9\\.9\\.9 is available (running 0\\.1\\.2)" (car seen)))
          ;; A tag is reported once per session, unless the check is forced
          (should (equal (funcall run :url newer) '("v9.9.9" "0.1.2" reported)))
          (should (= 1 (length seen)))
          (should (equal (funcall run :url newer :force t) '("v9.9.9" "0.1.2" newer)))
          (should (equal (funcall run :url equal) '("v0.1.2" "0.1.2" up-to-date)))
          (should (equal (funcall run :url schema) '(nil "0.1.2" invalid)))
          (should (equal (funcall run :url invalid) '(nil "0.1.2" invalid)))
          (should (equal (funcall run :url (concat "file://" dir "/missing.json"))
                         '(nil "0.1.2" no-data)))
          (let ((zig-analyzer-check-updates nil))
            (should (equal (funcall run :url newer) '(nil nil disabled))))
          (should (= 2 (length seen))))
      (delete-directory dir t))))

(ert-deftest zig-analyzer-update-check-scheduled-for-zig-analyzer-only ()
  (let ((zig-analyzer--update-scheduled nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (&rest args) (push args timers)))
              ((symbol-function 'eglot--server-info)
               (lambda (server) (list :name server))))
      (zig-analyzer--schedule-update-check "zls")
      (should-not timers)
      (zig-analyzer--schedule-update-check "zig-analyzer")
      (zig-analyzer--schedule-update-check "zig-analyzer")
      (should (= 1 (length timers))))))

(ert-deftest zig-analyzer-plist-data-converts-lsp-mode-objects ()
  (let ((table (make-hash-table :test 'equal))
        (inner (make-hash-table :test 'equal)))
    (puthash "name" "a" inner)
    (puthash "items" (vector inner) table)
    (puthash "count" 2 table)
    (let ((out (zig-analyzer--plist-data table)))
      (should (= 2 (plist-get out :count)))
      (should (equal "a" (plist-get (aref (plist-get out :items) 0) :name))))))

(ert-deftest zig-analyzer-restart-reconnects-from-a-view ()
  (let* ((source (generate-new-buffer " zig-source"))
         (view (generate-new-buffer " zig-view"))
         (log nil))
    (unwind-protect
        (cl-letf (((symbol-function 'eglot--managed-buffers) (lambda (_) (list source)))
                  ((symbol-function 'eglot-shutdown) (lambda (&rest _) (push 'shutdown log)))
                  ((symbol-function 'eglot--guess-contact) (lambda () (list (current-buffer))))
                  ((symbol-function 'eglot--connect)
                   (lambda (b) (push (cons 'connect b) log))))
          (zig-analyzer--restart-server 'server view)
          (should (equal (reverse log) (list 'shutdown (cons 'connect source)))))
      (kill-buffer source)
      (kill-buffer view))))

(ert-deftest zig-analyzer-view-refresh-finds-the-restarted-server ()
  (let ((new (list 'new)))
    (with-temp-buffer
      (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (s) (eq s new)))
                ((symbol-function 'zig-analyzer--client-target) (lambda () new)))
        (should (eq new (zig-analyzer--live-target new)))
        (let ((buffer (generate-new-buffer " zig-live")))
          (unwind-protect
              (progn
                (with-current-buffer buffer
                  (zig-mode)
                  (setq buffer-file-name (expand-file-name "a.zig" default-directory)))
                (should (eq new (zig-analyzer--live-target 'dead))))
            (with-current-buffer buffer (set-buffer-modified-p nil) (setq buffer-file-name nil))
            (kill-buffer buffer)))))))

(provide 'zig-analyzer-test)

;;; zig-analyzer-test.el ends here

(ert-deftest zig-analyzer-view-follow-widens-a-narrowed-source ()
  (let ((source (generate-new-buffer " zig-narrowed"))
        (view (generate-new-buffer " zig-view")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "aaa\nbbb\nccc\n")
            (narrow-to-region 1 4))
          (with-current-buffer view
            (insert (propertize "line" 'zig-analyzer-target '(:range 8 11)))
            (goto-char (point-min))
            (setq zig-analyzer--view-source source)
            (cl-letf (((symbol-function 'pop-to-buffer) #'set-buffer))
              (zig-analyzer-view-follow))
            (should (eq (current-buffer) source))
            (should (= (point) 9))
            (should (= (point-min) 1))
            (should (= (point-max) 13))))
      (kill-buffer source)
      (kill-buffer view))))

(ert-deftest zig-analyzer-view-follow-opens-files-on-the-remote-host ()
  (let (opened)
    (with-temp-buffer
      (setq default-directory "/ssh:host:/work/app/")
      (insert (propertize "line" 'zig-analyzer-target '(:file "/work/app/src/a.zig")))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'find-file-other-window)
                 (lambda (file) (setq opened file))))
        (zig-analyzer-view-follow)))
    (should (equal opened "/ssh:host:/work/app/src/a.zig"))))

(ert-deftest zig-analyzer-server-version-of-an-lsp-workspace ()
  (cl-letf (((symbol-function 'lsp-workspace-server-version)
             (lambda (workspace) (and (eq workspace 'ws) "0.1.2"))))
    (should (equal "0.1.2" (zig-analyzer--server-version '(lsp . ws))))
    (should-not (zig-analyzer--server-version '(lsp . other)))))
