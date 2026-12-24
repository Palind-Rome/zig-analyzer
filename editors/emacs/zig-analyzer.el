;;; zig-analyzer.el --- Zig language server integration -*- lexical-binding: t; -*-

;; Copyright (C) 2026 jinzhongjia

;; Author: jinzhongjia
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: languages tools
;; URL: https://github.com/jinzhongjia/zig-analyzer
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Registers the zig-analyzer language server with Eglot (the default) or
;; lsp-mode and adds commands for the server's own requests.  It needs a Zig
;; major mode such as `zig-mode' or `zig-ts-mode' (both on MELPA), Eglot (built
;; in since Emacs 29) or the lsp-mode package, and the zig-analyzer server.
;;
;;     (require 'zig-analyzer)
;;     (zig-analyzer-mode 1)
;;
;; To use lsp-mode instead of Eglot, install lsp-mode and set
;; `zig-analyzer-client' before enabling the mode:
;;
;;     (require 'zig-analyzer)
;;     (setq zig-analyzer-client 'lsp-mode)
;;     (zig-analyzer-mode 1)
;;
;; The server is `zig-analyzer-executable' when set, else the release installed
;; by `M-x zig-analyzer-install-server', else zig-analyzer in PATH.  That
;; command checks the release's minisign signature and SHA-256 before
;; installing it.
;; Settings are a plist in `zig-analyzer-settings'; see
;; `zig-analyzer.default.zon' in the zig-analyzer repository for the options.

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'json)
(require 'project)
(require 'subr-x)

(declare-function make-lsp-client "lsp-mode" (&rest args))
(declare-function lsp-deferred "lsp-mode" ())
(declare-function lsp-register-client "lsp-mode" (client))
(declare-function lsp-register-custom-settings "lsp-mode" (props))
(declare-function lsp-stdio-connection "lsp-mode" (command &optional test-command))
(declare-function lsp-request "lsp-mode" (method params &rest args))
(declare-function lsp-workspaces "lsp-mode" ())
(declare-function lsp-workspace-restart "lsp-mode" (workspace))
(declare-function lsp-workspace-show-log "lsp-mode" (workspace))
(declare-function lsp--client-server-id "lsp-mode" (client))
(declare-function lsp--workspace-client "lsp-mode" (workspace))
(declare-function lsp--path-to-uri "lsp-mode" (path))

(defvar lsp-clients)
(defvar lsp-client-settings)
(defvar lsp--cur-workspace)
(defvar lsp-log-io)
(defvar lsp-response-timeout)

(declare-function lsp--workspace-root "lsp-mode" (workspace))
(declare-function lsp--session-workspaces "lsp-mode" (session))
(declare-function lsp-session "lsp-mode" ())

(defgroup zig-analyzer nil
  "Zig language server integration."
  :group 'languages
  :prefix "zig-analyzer-")

(defun zig-analyzer--default-install-directory ()
  "Return the default directory for releases installed by this package."
  (expand-file-name
   "emacs/zig-analyzer"
   (if (eq system-type 'windows-nt)
       (or (getenv "LOCALAPPDATA") "~/AppData/Local")
     (or (getenv "XDG_DATA_HOME") "~/.local/share"))))

(defcustom zig-analyzer-executable nil
  "Command that starts the zig-analyzer language server.
When nil, use the release installed by `zig-analyzer-install-server', else
`zig-analyzer' in PATH.  A non-nil value takes precedence over the installed
release, for example for a server built from source."
  :type '(choice (const :tag "Installed release, else PATH" nil) string)
  :group 'zig-analyzer)

(defcustom zig-analyzer-install-directory
  (zig-analyzer--default-install-directory)
  "Directory in which `zig-analyzer-install-server' installs releases.
A release goes into a subdirectory named after it, and `current' names the
release in use."
  :type 'directory
  :group 'zig-analyzer)

(defcustom zig-analyzer-releases-url
  "https://releases.zig-analyzer.dev"
  "Release server that `zig-analyzer-install-server' downloads from.
It serves `latest/download/<file>' and `download/<tag>/<file>'."
  :type 'string
  :group 'zig-analyzer)

(defcustom zig-analyzer-public-key
  "RWRbma3B4tRgvIsJxiSxTvwoOWB6wvqxTEDgWVaJk0XMSeW9THbHBVj+"
  "Minisign public key of the zig-analyzer release key.
This is the key in `minisign.pub' in the zig-analyzer repository."
  :type 'string
  :group 'zig-analyzer)

(defcustom zig-analyzer-minisign-executable "minisign"
  "Minisign executable used to check release signatures.
When nil or an empty string, the signature of `SHA256SUMS' is not checked,
with a warning; only the SHA-256 of the archive is checked.  A non-nil value
must name an executable."
  :type '(choice (const :tag "Do not check the signature" nil) string)
  :group 'zig-analyzer)

(defcustom zig-analyzer-settings nil
  "Settings sent to zig-analyzer.
With Eglot they are sent as initializationOptions; with lsp-mode they are
returned from `workspace/configuration'.

The value is a plist with the structure of `zig-analyzer.default.zon':
`.build = .{ .args = .{\"-Dfoo\"} }' is
`(:build (:args [\"-Dfoo\"]))'.  JSON arrays are vectors and JSON false is
`:json-false'.  Settings in a project's `zig-analyzer.zon' take precedence
over this value."
  :type '(plist :key-type symbol :value-type sexp)
  :group 'zig-analyzer)

(defcustom zig-analyzer-request-timeout 60
  "Seconds to wait for a reply to a zig-analyzer request."
  :type 'number
  :group 'zig-analyzer)

(defcustom zig-analyzer-client 'eglot
  "LSP client used by `zig-analyzer-setup' and `zig-analyzer-mode'.
`eglot' uses Eglot (built in since Emacs 29).  `lsp-mode' uses the lsp-mode
package, which must be installed."
  :type '(choice (const :tag "Eglot" eglot)
                 (const :tag "lsp-mode" lsp-mode))
  :group 'zig-analyzer)

(defvar zig-analyzer--registered-program nil
  "The `eglot-server-programs' entry added by `zig-analyzer-setup'.")

(defvar zig-analyzer--registered-client nil
  "The client backend registered by `zig-analyzer-setup', or nil.")

(defvar zig-analyzer--lsp-setting-paths nil
  "Paths registered in `lsp-mode' for the current `zig-analyzer-settings'.")

(defvar zig-analyzer--installed-hooks nil
  "Startup hooks installed by `zig-analyzer-mode', as (HOOK . FUNCTION) pairs.")

(defconst zig-analyzer--lsp-server-id 'zig-analyzer
  "Server id of the zig-analyzer client registered with lsp-mode.")

(defconst zig-analyzer--lsp-server-ids
  (list zig-analyzer--lsp-server-id
        (intern (format "%s-tramp" zig-analyzer--lsp-server-id)))
  "Server ids registered with lsp-mode for local and remote workspaces.")

(defconst zig-analyzer--hooks '(zig-mode-hook zig-ts-mode-hook)
  "Major mode hooks in which `zig-analyzer-mode' starts its LSP client.")

(defconst zig-analyzer--optimize-modes '("ReleaseSafe" "ReleaseFast")
  "Optimize modes of published zig-analyzer releases.")

(defun zig-analyzer--executable-name ()
  "Return the file name of the server executable on this system."
  (if (eq system-type 'windows-nt) "zig-analyzer.exe" "zig-analyzer"))

(defun zig-analyzer--target ()
  "Return `<arch>-<os>' of the release for this system, or nil."
  (let* ((configuration (downcase system-configuration))
         (arch (cond ((string-match-p "\\`\\(x86_64\\|amd64\\)" configuration)
                      "x86_64")
                     ((string-match-p "\\`\\(aarch64\\|arm64\\)" configuration)
                      "aarch64")))
         (os (cond ((eq system-type 'gnu/linux) "linux")
                   ((eq system-type 'darwin) "macos")
                   ((eq system-type 'windows-nt) "windows"))))
    (when (and arch os)
      (concat arch "-" os))))

(defun zig-analyzer-installed ()
  "Return (EXE . RELEASE) for the installed server, or nil.
RELEASE is the directory named by `current' in
`zig-analyzer-install-directory'."
  (let* ((dir (expand-file-name zig-analyzer-install-directory))
         (current (expand-file-name "current" dir)))
    (when (file-readable-p current)
      (let ((release (string-trim
                      (with-temp-buffer
                        (insert-file-contents current)
                        (buffer-string)))))
        (when (string-match-p "\\`zig-analyzer-v[0-9A-Za-z._-]+\\'" release)
          (let ((exe (expand-file-name
                      (concat release "/" (zig-analyzer--executable-name))
                      dir)))
            (when (file-executable-p exe)
              (cons exe release))))))))

(defun zig-analyzer--command ()
  "Return the server command: the configured one, the installed one, or PATH."
  (or (and zig-analyzer-executable
           (not (string-empty-p zig-analyzer-executable))
           zig-analyzer-executable)
      (car (zig-analyzer-installed))
      "zig-analyzer"))

(defun zig-analyzer--server-program ()
  "Return the `eglot-server-programs' entry for zig-analyzer."
  (cons '(zig-mode zig-ts-mode)
        (append (list (zig-analyzer--command))
                (when zig-analyzer-settings
                  (list :initializationOptions zig-analyzer-settings)))))

(defun zig-analyzer--without-workspace-configuration (configuration)
  "Return CONFIGURATION without its zig-analyzer section."
  (if (or (null configuration)
          (and (listp configuration) (not (functionp configuration))))
      (cl-loop for (key value) on configuration by #'cddr
               unless (eq key :zig-analyzer)
               append (list key value))
    configuration))

(defun zig-analyzer--workspace-configuration (configuration settings)
  "Return CONFIGURATION with its zig-analyzer section set to SETTINGS.
Remove the section when SETTINGS is nil.  Leave a function (a per-project
configuration) unchanged."
  (if (or (null configuration)
          (and (listp configuration) (not (functionp configuration))))
      (if settings
          (plist-put (copy-sequence configuration) :zig-analyzer settings)
        (zig-analyzer--without-workspace-configuration configuration))
    configuration))

(defun zig-analyzer--project-marker-p (directory)
  "Return non-nil when DIRECTORY has `build.zig' or `.git', by exact name.

Comparing directory entries keeps `Build.zig' from matching on
case-insensitive file systems; `file-exists-p' would find the standard
library's `std/Build.zig' for `build.zig'."
  (when-let ((entries (ignore-errors (directory-files directory nil nil t))))
    (or (member "build.zig" entries)
        (member ".git" entries))))

(defun zig-analyzer--project (dir)
  "Return the Zig project root above DIR for `project-find-functions'.

The root is the nearest directory with `build.zig' or `.git'.  This keeps a
Zig project inside a larger repository from being analyzed as part of the
repository root, and keeps a file in `src' from making `src' its own root."
  (when (or (derived-mode-p 'zig-mode) (derived-mode-p 'zig-ts-mode))
    (when-let ((root (locate-dominating-file
                      dir #'zig-analyzer--project-marker-p)))
      (cons 'transient (directory-file-name (expand-file-name root))))))

(defun zig-analyzer--settings-paths (settings prefix)
  "Return the leaf paths of SETTINGS below PREFIX as a list of (PATH . VALUE).
SETTINGS is a plist as in `zig-analyzer-settings'."
  (let (result)
    (cl-loop for (key value) on settings by #'cddr
             do (let* ((name (string-remove-prefix
                              ":" (if (symbolp key) (symbol-name key)
                                    (format "%s" key))))
                       (path (concat prefix "." name)))
                  (if (and (consp value) (keywordp (car value)))
                      (setq result
                            (append result
                                    (zig-analyzer--settings-paths value path)))
                    (setq result (append result (list (cons path value)))))))
    result))

(defun zig-analyzer--lsp-unregister-settings ()
  "Remove the settings this package registered in lsp-mode."
  (when (and zig-analyzer--lsp-setting-paths
             (boundp 'lsp-client-settings))
    (dolist (path zig-analyzer--lsp-setting-paths)
      (remhash path lsp-client-settings)))
  (setq zig-analyzer--lsp-setting-paths nil))

(defun zig-analyzer--lsp-register-settings ()
  "Register `zig-analyzer-settings' as lsp-mode client settings."
  (zig-analyzer--lsp-unregister-settings)
  (when zig-analyzer-settings
    (let ((entries
           (mapcar (lambda (entry)
                     (let ((value (cdr entry)))
                       (list (car entry) (lambda () value))))
                   (zig-analyzer--settings-paths
                    zig-analyzer-settings "zig-analyzer"))))
      (setq zig-analyzer--lsp-setting-paths (mapcar #'car entries))
      (lsp-register-custom-settings entries))))

(defun zig-analyzer--lsp-client ()
  "Return the lsp-mode client of zig-analyzer."
  (make-lsp-client
   :new-connection (lsp-stdio-connection #'zig-analyzer--command)
   :major-modes '(zig-mode zig-ts-mode)
   :priority 10
   :server-id zig-analyzer--lsp-server-id))

(defun zig-analyzer--lsp-workspace ()
  "Return the lsp-mode workspace of zig-analyzer for the current buffer, or nil."
  (when (featurep 'lsp-mode)
    (cl-find-if (lambda (workspace)
                  (memq (lsp--client-server-id (lsp--workspace-client workspace))
                        zig-analyzer--lsp-server-ids))
                (lsp-workspaces))))

(defun zig-analyzer--lsp-unregister ()
  "Remove the lsp-mode client and settings registered by this package."
  (zig-analyzer--lsp-unregister-settings)
  (remove-hook 'lsp-after-initialize-hook #'zig-analyzer--schedule-lsp-update-check)
  (when (and (boundp 'lsp-clients) (hash-table-p lsp-clients))
    (dolist (id zig-analyzer--lsp-server-ids)
      (remhash id lsp-clients))))

(defun zig-analyzer--eglot-unregister ()
  "Remove the Eglot registration and workspace configuration of zig-analyzer."
  (when zig-analyzer--registered-program
    (setq eglot-server-programs
          (delete zig-analyzer--registered-program eglot-server-programs))
    (setq zig-analyzer--registered-program nil))
  (remove-hook 'eglot-connect-hook #'zig-analyzer--schedule-update-check)
  (setq-default eglot-workspace-configuration
                (zig-analyzer--without-workspace-configuration
                 (default-value 'eglot-workspace-configuration))))

(defun zig-analyzer--register-eglot ()
  "Register zig-analyzer with Eglot."
  (require 'eglot)
  (when zig-analyzer--registered-program
    (setq eglot-server-programs
          (delete zig-analyzer--registered-program eglot-server-programs)))
  (setq zig-analyzer--registered-program (zig-analyzer--server-program))
  (setq eglot-server-programs
        (cons zig-analyzer--registered-program eglot-server-programs))
  (add-to-list 'project-find-functions #'zig-analyzer--project)
  (add-hook 'eglot-connect-hook #'zig-analyzer--schedule-update-check)
  (setq-default eglot-workspace-configuration
                (zig-analyzer--workspace-configuration
                 (default-value 'eglot-workspace-configuration)
                 zig-analyzer-settings)))

(defun zig-analyzer--register-lsp-mode ()
  "Register zig-analyzer with lsp-mode."
  (zig-analyzer--lsp-register-settings)
  (lsp-register-client (zig-analyzer--lsp-client))
  (add-hook 'lsp-after-initialize-hook #'zig-analyzer--schedule-lsp-update-check)
  (add-to-list 'project-find-functions #'zig-analyzer--project))

(defun zig-analyzer--hook-present-p (hook function)
  "Return non-nil when FUNCTION is in the value of HOOK."
  (let ((value (and (boundp hook) (symbol-value hook))))
    (or (eq value function)
        (and (consp value) (memq function value)))))

(defun zig-analyzer--remove-startup-hooks ()
  "Remove the startup hooks installed by `zig-analyzer-mode'."
  (dolist (entry zig-analyzer--installed-hooks)
    (remove-hook (car entry) (cdr entry)))
  (setq zig-analyzer--installed-hooks nil))

(defun zig-analyzer--install-startup-hooks ()
  "Start the selected client in the Zig mode hooks.
Replace the hooks this package installed previously, and leave hooks that
were already in the mode hooks before the mode was enabled in place."
  (zig-analyzer--remove-startup-hooks)
  (let ((start (if (eq zig-analyzer-client 'lsp-mode)
                   #'lsp-deferred
                 #'eglot-ensure)))
    (dolist (hook zig-analyzer--hooks)
      (unless (zig-analyzer--hook-present-p hook start)
        (add-hook hook start)
        (push (cons hook start) zig-analyzer--installed-hooks)))))

;;;###autoload
(defun zig-analyzer-setup ()
  "Register zig-analyzer with the client selected by `zig-analyzer-client'.

For Eglot this adds the server to `eglot-server-programs'.  For lsp-mode it
registers a client with higher priority than the built-in ZLS client and
makes `zig-analyzer-settings' available through `workspace/configuration'.
Use `zig-analyzer-mode' to also start the client in Zig buffers."
  (interactive)
  (unless (memq zig-analyzer-client '(eglot lsp-mode))
    (user-error "zig-analyzer: unknown client %S" zig-analyzer-client))
  (when (and (eq zig-analyzer-client 'lsp-mode)
             (not (require 'lsp-mode nil t)))
    (user-error "zig-analyzer: lsp-mode is not installed"))
  (when (and zig-analyzer--registered-client
             (not (eq zig-analyzer--registered-client zig-analyzer-client)))
    (pcase zig-analyzer--registered-client
      ('eglot (zig-analyzer--eglot-unregister))
      ('lsp-mode (zig-analyzer--lsp-unregister))))
  (pcase zig-analyzer-client
    ('eglot
     (zig-analyzer--register-eglot)
     (setq zig-analyzer--registered-client 'eglot)
     (message "zig-analyzer: registered with Eglot"))
    ('lsp-mode
     (zig-analyzer--register-lsp-mode)
     (setq zig-analyzer--registered-client 'lsp-mode)
     (message "zig-analyzer: registered with lsp-mode")))
  (when zig-analyzer--installed-hooks
    (zig-analyzer--install-startup-hooks)))

(defun zig-analyzer--unregister ()
  "Remove the registration and settings of the active LSP client."
  (pcase zig-analyzer--registered-client
    ('eglot (zig-analyzer--eglot-unregister))
    ('lsp-mode (zig-analyzer--lsp-unregister)))
  (setq zig-analyzer--registered-client nil)
  (setq project-find-functions
        (delete #'zig-analyzer--project project-find-functions)))

;;;###autoload
(define-minor-mode zig-analyzer-mode
  "Start the zig-analyzer server for Zig and ZON buffers.

When enabled, register zig-analyzer with `zig-analyzer-client' and start it in
`zig-mode' and `zig-ts-mode' buffers."
  :global t
  :group 'zig-analyzer
  (if zig-analyzer-mode
      (progn
        (zig-analyzer-setup)
        (zig-analyzer--install-startup-hooks))
    (zig-analyzer--remove-startup-hooks)
    (zig-analyzer--unregister)))

(defvar-local zig-analyzer--view-server nil
  "The server whose answer this view shows.")

(defun zig-analyzer--lsp-workspace-p (target)
  "Return non-nil when TARGET is an lsp-mode workspace, as `(lsp . WORKSPACE)'."
  (eq (car-safe target) 'lsp))

(defun zig-analyzer--current-server ()
  "Return the Eglot server that serves the current buffer.
In a view, that is the server whose answer it shows."
  (or (eglot-current-server)
      (and zig-analyzer--view-server
           (not (zig-analyzer--lsp-workspace-p zig-analyzer--view-server))
           (jsonrpc-running-p zig-analyzer--view-server)
           zig-analyzer--view-server)
      (user-error "No zig-analyzer server for this buffer; start Eglot in a Zig buffer")))

(defun zig-analyzer--client-target ()
  "Return the lsp-mode workspace, as `(lsp . WORKSPACE)', or Eglot server.
In a view, that is the server or workspace whose answer it shows."
  (or (when-let* ((workspace (zig-analyzer--lsp-workspace)))
        (cons 'lsp workspace))
      (and zig-analyzer--view-server
           (zig-analyzer--lsp-workspace-p zig-analyzer--view-server)
           (memq (cdr zig-analyzer--view-server)
                 (lsp--session-workspaces (lsp-session)))
           zig-analyzer--view-server)
      (zig-analyzer--current-server)))

(defun zig-analyzer--plist-data (value)
  "Return VALUE with its hash tables as plists, as `jsonrpc' answers.
lsp-mode answers with hash tables unless it was built to use plists."
  (cond
   ((hash-table-p value)
    (let (plist)
      (maphash (lambda (key item)
                 (setq plist (cons (zig-analyzer--plist-data item)
                                   (cons (if (keywordp key) key
                                           (intern (format ":%s" key)))
                                         plist))))
               value)
      (nreverse plist)))
   ((vectorp value) (vconcat (mapcar #'zig-analyzer--plist-data value)))
   ((consp value) (mapcar #'zig-analyzer--plist-data value))
   (t value)))

(defun zig-analyzer--request-to (target method params)
  "Send METHOD (a keyword) with PARAMS to TARGET, a server or workspace."
  (if (zig-analyzer--lsp-workspace-p target)
      (let ((lsp-response-timeout zig-analyzer-request-timeout)
            (lsp--cur-workspace (cdr target)))
        (zig-analyzer--plist-data
         (lsp-request (substring (symbol-name method) 1) params)))
    (jsonrpc-request target method params
                     :timeout zig-analyzer-request-timeout)))

(defun zig-analyzer--request (method params)
  "Send METHOD (a keyword) with PARAMS to the current zig-analyzer server."
  (zig-analyzer--request-to (zig-analyzer--client-target) method params))

(declare-function eglot--path-to-uri "eglot" (path))

(defun zig-analyzer--path-to-uri (path)
  "Return PATH as a file URI for the active client."
  (if (zig-analyzer--lsp-workspace)
      (lsp--path-to-uri path)
    (if (fboundp 'eglot-path-to-uri)
        (eglot-path-to-uri path)
      (eglot--path-to-uri path))))

(defun zig-analyzer--text-document ()
  "Return the textDocument parameter for the current buffer."
  (unless buffer-file-name
    (user-error "The buffer is not visiting a file"))
  `(:textDocument (:uri ,(zig-analyzer--path-to-uri buffer-file-name))))

;;; Installing releases

(defun zig-analyzer--executable-p (program)
  "Return non-nil when PROGRAM is an executable on this system."
  (if (file-name-absolute-p program)
      (file-executable-p program)
    (executable-find program)))

(defun zig-analyzer--run (program args &optional what)
  "Run PROGRAM with ARGS and return its output.
WHAT describes the action in an error message; it defaults to PROGRAM."
  (unless (zig-analyzer--executable-p program)
    (error "zig-analyzer: `%s` is not installed%s" program
           (if what (format " (%s)" what) "")))
  (with-temp-buffer
    (let ((status (apply #'call-process program nil (list (current-buffer) t)
                         nil args)))
      (unless (and (integerp status) (zerop status))
        (let ((output (string-trim (buffer-string))))
          (error "zig-analyzer: %s failed%s"
                 (or what program)
                 (if (string-empty-p output) "" (concat ": " output)))))
      (string-trim (buffer-string)))))

(defun zig-analyzer--download (url file)
  "Download URL to FILE with curl."
  (condition-case err
      (zig-analyzer--run "curl"
                         (list "-fsSL" "--proto" "=https,file"
                               "--retry" "3" "--connect-timeout" "30"
                               "-o" file url)
                         (format "downloading %s" url))
    (error
     (error "zig-analyzer: Cannot download %s: %s"
            url (error-message-string err)))))

(defun zig-analyzer--read-file (file)
  "Return the contents of FILE as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun zig-analyzer--sha256 (file)
  "Return the SHA-256 of FILE as a hexadecimal string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun zig-analyzer--hash-from-sums (sums archive)
  "Return the SHA-256 that SUMS lists for ARCHIVE, or nil."
  (let (hash)
    (dolist (line (split-string (zig-analyzer--read-file sums) "\n"))
      (setq line (string-remove-suffix "\r" line))
      (when (string-match "\\`\\([0-9a-fA-F]\\{64\\}\\)  \\(.+\\)\\'" line)
        (when (equal (match-string 2 line) archive)
          (setq hash (downcase (match-string 1 line))))))
    hash))

(defun zig-analyzer--trusted-comment-from-signature (file)
  "Return the trusted comment in minisign signature FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (forward-line 2)
    (when (looking-at "^trusted comment: \\(.*\\)$")
      (string-trim (match-string 1)))))

(defun zig-analyzer--verify-signature (sums signature)
  "Verify the minisign SIGNATURE of SUMS and return its trusted comment.
When `zig-analyzer-minisign-executable' is nil or empty, only read the
comment and warn that the signature is not checked."
  (let ((minisign zig-analyzer-minisign-executable))
    (if (and minisign (not (string-empty-p minisign)))
        (let ((output (progn
                        (unless (zig-analyzer--executable-p minisign)
                          (error "zig-analyzer: `%s` is not installed; install minisign or set `zig-analyzer-minisign-executable' to nil"
                                 minisign))
                        (condition-case err
                            (zig-analyzer--run
                             minisign
                             (list "-V" "-Q" "-P" (string-trim zig-analyzer-public-key)
                                   "-x" signature "-m" sums)
                             "checking the SHA256SUMS signature")
                          (error
                           (error "zig-analyzer: SHA256SUMS: the signature does not verify with the release key (%s)"
                                  (error-message-string err)))))))
          (when (string-empty-p output)
            (error "zig-analyzer: SHA256SUMS: the signature has no trusted comment"))
          (if (string-match "\\`trusted comment: \\(.*\\)\\'" output)
              (match-string 1 output)
            output))
      (message "zig-analyzer: minisign is not installed, so the signature of SHA256SUMS is not checked")
      (or (zig-analyzer--trusted-comment-from-signature signature)
          (error "zig-analyzer: SHA256SUMS: no trusted comment")))))

(defun zig-analyzer--tar-program ()
  "Return the tar executable to unpack a release with."
  (if (eq system-type 'windows-nt)
      (let ((path (expand-file-name
                   "System32/tar.exe"
                   (or (getenv "SystemRoot") "C:/Windows"))))
        (if (file-executable-p path) path "tar"))
    "tar"))

(defun zig-analyzer--extract (archive directory)
  "Unpack ARCHIVE into DIRECTORY."
  (let ((zip (eq system-type 'windows-nt)))
    (zig-analyzer--run (zig-analyzer--tar-program)
                       (list (if zip "-xf" "-xzf") archive "-C" directory)
                       (format "unpacking %s" (file-name-nondirectory archive)))))

(defun zig-analyzer--write-current (directory release)
  "Make RELEASE the current release in DIRECTORY."
  (let ((current (expand-file-name "current" directory))
        (tmp (make-temp-file (expand-file-name ".current-" directory))))
    (unwind-protect
        (progn
          (with-temp-file tmp
            (insert release "\n"))
          (rename-file tmp current t))
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun zig-analyzer--remove-others (directory release)
  "Remove installed releases in DIRECTORY other than RELEASE."
  (dolist (entry (directory-files directory nil "\\`zig-analyzer-"))
    (unless (equal entry release)
      (ignore-errors
        (delete-directory (expand-file-name entry directory) t)))))

(defun zig-analyzer--install (version optimize)
  "Install a zig-analyzer release of VERSION and OPTIMIZE.
See `zig-analyzer-install-server'."
  (setq version (if version
                    (string-trim (if (symbolp version)
                                     (symbol-name version)
                                   version))
                  nil))
  (setq version (unless (or (null version)
                            (string-empty-p version)
                            (equal version "latest"))
                  version))
  (setq optimize (string-trim
                  (or (if (symbolp optimize) (symbol-name optimize) optimize)
                      "ReleaseSafe")))
  (unless (member optimize zig-analyzer--optimize-modes)
    (error "zig-analyzer: Unknown optimize mode %s" optimize))
  (when (and version
             (not (string-match-p "\\`v[0-9]+\\.[0-9]+\\.[0-9]+[0-9A-Za-z.-]*\\'"
                                  version)))
    (error "zig-analyzer: %S is not a release tag (such as v0.1.1)" version))
  (let ((target (zig-analyzer--target)))
    (unless target
      (error "zig-analyzer: No release for %s; build zig-analyzer from source and set `zig-analyzer-executable'"
             system-configuration))
    (let ((directory (expand-file-name zig-analyzer-install-directory))
          (temporary nil))
      (make-directory directory t)
      (setq temporary (make-temp-file (expand-file-name ".tmp-" directory) t))
      (unwind-protect
          (let* ((base (if version
                           (format "%s/download/%s" zig-analyzer-releases-url version)
                         (format "%s/latest/download" zig-analyzer-releases-url)))
                 (sums (expand-file-name "SHA256SUMS" temporary))
                 (signature (expand-file-name "SHA256SUMS.minisig" temporary)))
            (message "zig-analyzer: looking up %s" (or version "the latest release"))
            (zig-analyzer--download (concat base "/SHA256SUMS") sums)
            (zig-analyzer--download (concat base "/SHA256SUMS.minisig") signature)
            (let* ((comment (zig-analyzer--verify-signature sums signature))
                   (tag (and (string-match
                              "\\`zig-analyzer \\(v[0-9A-Za-z._-]+\\)\\'" comment)
                             (match-string 1 comment))))
              (unless tag
                (error "zig-analyzer: SHA256SUMS: unexpected trusted comment %S" comment))
              (when (and version (not (equal tag version)))
                (error "zig-analyzer: SHA256SUMS is signed for %s, not %s"
                       tag version))
              (let* ((release (format "zig-analyzer-%s-%s-%s"
                                      tag target optimize))
                     (archive-name (concat release
                                           (if (eq system-type 'windows-nt)
                                               ".zip" ".tar.gz")))
                     (hash (zig-analyzer--hash-from-sums sums archive-name))
                     (exe-name (zig-analyzer--executable-name))
                     (exe (expand-file-name (concat release "/" exe-name)
                                            directory)))
                (unless hash
                  (error "zig-analyzer: %s has no %s" tag archive-name))
                (unless (and (zig-analyzer-installed)
                             (equal (cdr (zig-analyzer-installed)) release))
                  (message "zig-analyzer: downloading %s" archive-name)
                  (let ((archive (expand-file-name archive-name temporary)))
                    ;; From the checked release: latest may have moved on since
                    ;; SHA256SUMS was downloaded.
                    (zig-analyzer--download
                     (format "%s/download/%s/%s" zig-analyzer-releases-url
                             tag archive-name)
                     archive)
                    (unless (equal (zig-analyzer--sha256 archive) hash)
                      (error "zig-analyzer: %s: the SHA-256 does not match SHA256SUMS"
                             archive-name))
                    (zig-analyzer--extract archive temporary)
                    (let ((unpacked (expand-file-name
                                     (concat release "/" exe-name) temporary)))
                      (unless (file-exists-p unpacked)
                        (error "zig-analyzer: %s has no %s/%s"
                               archive-name release exe-name))
                      (unless (eq system-type 'windows-nt)
                        (set-file-modes unpacked #o755))
                      (unless (file-executable-p unpacked)
                        (error "zig-analyzer: %s has no executable %s/%s"
                               archive-name release exe-name))
                      (zig-analyzer--run unpacked (list "--version")
                                         "the downloaded server does not run")
                      (let ((destination (expand-file-name release directory)))
                        (when (file-exists-p destination)
                          (delete-directory destination t))
                        (rename-file (expand-file-name release temporary)
                                     destination)
                        (zig-analyzer--write-current directory release)
                        (zig-analyzer--remove-others directory release)))))
                (cons exe release))))
        (when (and temporary (file-directory-p temporary))
          (delete-directory temporary t))))))

(defun zig-analyzer--restart-server (server buffer)
  "Restart SERVER, with the server program of BUFFER's project."
  ;; A view is not managed by the server: reconnect from a Zig buffer, and
  ;; before shutting the server down, so a failure leaves it running.
  (let ((source (if (memq buffer (eglot--managed-buffers server))
                    buffer
                  (or (car (eglot--managed-buffers server))
                      (user-error "No Zig buffer of this server to restart from")))))
    (eglot-shutdown server nil 5)
    (with-current-buffer source
      (apply #'eglot--connect (eglot--guess-contact)))))

;;;###autoload
(defun zig-analyzer-install-server (&optional version optimize)
  "Download and install a zig-analyzer release.
VERSION is \"latest\" (the default) or a release tag such as \"v0.1.1\".
OPTIMIZE is \"ReleaseSafe\" (the default) or \"ReleaseFast\".  The release's
SHA256SUMS must be signed by `zig-analyzer-public-key' and name the release,
and the archive must have the SHA-256 that SHA256SUMS lists for it.  The
release goes into `zig-analyzer-install-directory' and is used by default;
a non-nil `zig-analyzer-executable' stays in use instead."
  (interactive
   (list (read-string "zig-analyzer release (latest or a tag such as v0.1.1): "
                      "latest")
         (completing-read "Optimize: " zig-analyzer--optimize-modes
                          nil t nil nil "ReleaseSafe")))
  (let ((server (ignore-errors (eglot-current-server)))
        (workspace (zig-analyzer--lsp-workspace))
        (buffer (current-buffer)))
    (let ((installed (zig-analyzer--install version optimize)))
      (message "zig-analyzer: installed %s" (cdr installed))
      ;; The Eglot entry captured the previous installed path.
      (when (and (null zig-analyzer-executable) zig-analyzer--registered-program)
        (zig-analyzer-setup))
      (cond
       (zig-analyzer-executable
        (message "zig-analyzer-executable is set, so the installed release is not used"))
       (workspace
        (condition-case err
            (lsp-workspace-restart workspace)
          (error
           (message "zig-analyzer: installed, but restarting lsp-mode failed: %s"
                    (error-message-string err)))))
       ((and server zig-analyzer--registered-program)
        (condition-case err
            (zig-analyzer--restart-server server buffer)
          (error
           (message "zig-analyzer: installed, but restarting Eglot failed: %s"
                    (error-message-string err)))))
       (t
        (message "zig-analyzer: new Zig buffers use the installed release")))
      installed)))

;;; Views

;; The results of the server's inspection requests, rendered as text: each line
;; can lead to a file, a module, or a byte range of the source file (RET follows
;; it).  In the syntax tree, the range of the node at point is highlighted in the
;; source buffer.  The layout is the same as in the other editor integrations.

(defconst zig-analyzer--view-faces
  '((type . font-lock-type-face)
    (token . font-lock-variable-name-face)
    (string . font-lock-string-face)
    (comment . font-lock-comment-face)
    (number . font-lock-constant-face)
    (title . bold)
    (label . font-lock-keyword-face)
    (path . font-lock-function-name-face)
    (error . error))
  "Faces of the styles of view text.")

(defconst zig-analyzer--std-module 4294967295
  "The module index of the standard library in `moduleGraph' imports.")

(defvar-local zig-analyzer--view-source nil
  "The buffer whose byte ranges the lines of this view lead to.")

(defvar-local zig-analyzer--view-modules nil
  "Alist of module index to the position of its line in this view.")

(defvar-local zig-analyzer--view-refresh nil
  "Function that requests and renders this view again.")

(defvar-local zig-analyzer--view-overlay nil
  "The overlay in the source buffer that shows the range of the line at point.")

(defun zig-analyzer--true-p (value)
  "Return non-nil when the JSON VALUE is true."
  (and value (not (eq value :json-false))))

(defun zig-analyzer--nonempty-p (value)
  "Return non-nil when VALUE is a non-empty string."
  (and (stringp value) (not (string-empty-p value))))

(defun zig-analyzer--list (value)
  "Return the JSON array VALUE as a list."
  (append value nil))

(defun zig-analyzer--bytes (n)
  "Return the byte count N in binary units."
  (let ((units ["B" "KiB" "MiB" "GiB" "TiB"])
        (i 0)
        (n (float n)))
    (while (and (>= n 1024) (< i (1- (length units))))
      (setq n (/ n 1024) i (1+ i)))
    (if (= i 0)
        (format "%d B" n)
      (format "%.1f %s" n (aref units i)))))

(defun zig-analyzer--view-path (path)
  "Return PATH relative to the view's directory when it is inside it."
  (let ((relative (file-relative-name path)))
    (if (or (file-name-absolute-p relative)
            (string-prefix-p "../" relative)
            (member relative '("." "./")))
        (abbreviate-file-name path)
      relative)))

(defun zig-analyzer--view-line (chunks &optional target)
  "Insert a line of CHUNKS leading to TARGET.
A chunk is a string or (TEXT . STYLE), STYLE a key of
`zig-analyzer--view-faces' or nil."
  (let ((start (point)))
    (dolist (chunk chunks)
      (if (stringp chunk)
          (insert chunk)
        (let ((face (alist-get (cdr chunk) zig-analyzer--view-faces)))
          (insert (if face
                      (propertize (car chunk) 'font-lock-face face)
                    (car chunk))))))
    (insert "\n")
    (when target
      (put-text-property start (point) 'zig-analyzer-target target))))

(defun zig-analyzer--view-value (chunks &optional target)
  "Return a field value line of CHUNKS leading to TARGET."
  (cons chunks target))

(defun zig-analyzer--view-fields (items)
  "Insert aligned `label value' lines for ITEMS, a list of (LABEL . VALUE).
VALUE is a string, or a list of `zig-analyzer--view-value' lines."
  (let ((width (apply #'max (mapcar (lambda (item) (length (car item))) items))))
    (dolist (item items)
      (let ((values (if (stringp (cdr item))
                        (list (zig-analyzer--view-value (list (cdr item))))
                      (cdr item))))
        (unless values
          (setq values (list (zig-analyzer--view-value
                              (list (cons "none" 'comment))))))
        (cl-loop for value in values
                 for i from 0
                 do (let ((label (if (= i 0) (car item) "")))
                      (zig-analyzer--view-line
                       (append (list (cons label 'label)
                                     (make-string (+ (- width (length label)) 2) ?\s))
                               (car value))
                       (cdr value))))))))

(defun zig-analyzer--view-table (rows indent &optional styles targets)
  "Insert ROWS (lists of cells) as columns; the first row is the header.
A column whose cells below the header all start with a number is aligned to
the right.  STYLES is the style of each column, TARGETS the target of each
row, both lists, and INDENT starts each line."
  (let* ((columns (apply #'max (mapcar #'length rows)))
         (widths (make-vector columns 0))
         (numeric (make-vector columns 'unknown)))
    (cl-loop for row in rows
             for r from 0
             do (cl-loop for cell in row
                         for i from 0
                         do (aset widths i (max (aref widths i) (string-width cell)))
                         (when (> r 0)
                           (if (string-match-p "\\`-?[0-9]" cell)
                               (when (eq (aref numeric i) 'unknown)
                                 (aset numeric i 'yes))
                             (aset numeric i 'no)))))
    (cl-loop for row in rows
             for r from 0
             do (let ((chunks (list indent)))
                  (cl-loop for cell in row
                           for i from 0
                           do (let ((pad (make-string (- (aref widths i) (string-width cell)) ?\s))
                                    (right (eq (aref numeric i) 'yes)))
                                (when (> i 0) (push "  " chunks))
                                (when right (push pad chunks))
                                (push (cons cell (if (= r 0) 'title (nth i styles))) chunks)
                                (when (and (not right) (< i (1- (length row))))
                                  (push pad chunks))))
                  (zig-analyzer--view-line (nreverse chunks) (nth r targets))))))

(defun zig-analyzer--render-syntax-tree (result)
  "Insert the syntax tree RESULT, the server's text form."
  (dolist (line (split-string (if (stringp result) result "") "\n" t))
    (cond
     ((string-match "\\`error@\\([0-9]+\\): \\(.*\\)\\'" line)
      (let ((at (string-to-number (match-string 1 line))))
        (zig-analyzer--view-line
         (list '("error" . error) (cons (concat "@" (match-string 1 line)) 'comment)
               ": " (cons (match-string 2 line) 'error))
         (list :range at at))))
     ((string-match "\\`\\([ \t]*\\)\\([[:alnum:]_]+\\)@\\([0-9]+\\)\\.\\.\\([0-9]+\\)\\(.*\\)\\'" line)
      (let ((kind (match-string 2 line))
            (start (match-string 3 line))
            (end (match-string 4 line))
            (rest (match-string 5 line)))
        (zig-analyzer--view-line
         (list (match-string 1 line)
               (cons kind (cond ((equal kind "error_node") 'error)
                                ((not (string-empty-p rest)) 'token)
                                (t 'type)))
               (cons (format "@%s..%s" start end) 'comment)
               (cons rest 'string))
         (list :range (string-to-number start) (string-to-number end)))))
     ;; A token without a range (servers before token ranges)
     ((string-match "\\`\\([ \t]*\\)\\([[:alnum:]_]+\\)\\( .*\\)\\'" line)
      (zig-analyzer--view-line
       (list (match-string 1 line) (cons (match-string 2 line) 'token)
             (cons (match-string 3 line) 'string))))
     (t (zig-analyzer--view-line (list line))))))

(defun zig-analyzer--render-module-graph (result)
  "Insert the module graph RESULT."
  (let* ((std (plist-get result :std_root))
         (std-target (and (zig-analyzer--nonempty-p std) (list :file std)))
         (modules (vconcat (plist-get result :modules)))
         (name (lambda (i)
                 (let ((m (and (< i (length modules)) (aref modules i))))
                   (cond ((null m) "unknown")
                         ((zig-analyzer--nonempty-p (plist-get m :root))
                          (zig-analyzer--view-path (plist-get m :root)))
                         (t "(generated, path not known yet)"))))))
    (zig-analyzer--view-line
     (list '("std" . title) "  "
           (if std-target
               (cons (zig-analyzer--view-path std) 'path)
             '("unknown" . comment)))
     std-target)
    (cl-loop
     for m across modules
     for i from 0
     do (let ((root (plist-get m :root))
              (files (plist-get m :files)))
          (zig-analyzer--view-line (list ""))
          (push (cons i (point)) zig-analyzer--view-modules)
          (zig-analyzer--view-line
           (list (cons (format "[%d]" i) 'number) " "
                 (cons (funcall name i) (if (zig-analyzer--nonempty-p root) 'path 'comment))
                 "  " (cons (format "%d file%s" files (if (= files 1) "" "s")) 'comment))
           (and (zig-analyzer--nonempty-p root) (list :file root)))
          (when (zig-analyzer--nonempty-p (plist-get m :builtin))
            (zig-analyzer--view-line
             (list "    " '("builtin" . label) " "
                   (cons (zig-analyzer--view-path (plist-get m :builtin)) 'path))
             (list :file (plist-get m :builtin))))
          (dolist (import (sort (zig-analyzer--list (plist-get m :imports))
                                (lambda (a b) (string< (plist-get a :name) (plist-get b :name)))))
            (let ((module (plist-get import :module))
                  (head (list "    " '("import" . label) " "
                              (cons (plist-get import :name) 'token) '(" → " . comment))))
              (if (eql module zig-analyzer--std-module)
                  (zig-analyzer--view-line (append head '(("std" . title))) std-target)
                (zig-analyzer--view-line
                 (append head (list (cons (format "[%d]" module) 'number) " "
                                    (funcall name module)))
                 (list :module module)))))))))

(defun zig-analyzer--render-file-status (result)
  "Insert the file status RESULT, nil when the server does not know the file."
  (if (null result)
      (zig-analyzer--view-line
       (list (cons "zig-analyzer does not know this file" 'comment)))
    (zig-analyzer--render-file-status-fields result)))

(defun zig-analyzer--render-file-status-fields (result)
  "Insert the fields of the file status RESULT."
  (zig-analyzer--view-fields
   (list
    (cons "File" (list (zig-analyzer--view-value
                        (list (cons (zig-analyzer--view-path (plist-get result :path)) 'path))
                        (list :file (plist-get result :path)))))
    (cons "Origin" (format "%s" (plist-get result :origin)))
    (cons "Context" (format "%s" (plist-get result :context)))
    (cons "Open" (if (zig-analyzer--true-p (plist-get result :open)) "yes" "no"))
    (cons "Modules"
          (mapcar (lambda (m)
                    (cond ((equal m "")
                           (zig-analyzer--view-value
                            (list '("(generated, path not known yet)" . comment))))
                          ((equal m "std")
                           (zig-analyzer--view-value (list '("std" . path))))
                          (t (zig-analyzer--view-value
                              (list (cons (zig-analyzer--view-path m) 'path))
                              (list :file m)))))
                  (zig-analyzer--list (plist-get result :modules))))
    (cons "Projects"
          (mapcar (lambda (p)
                    (let ((build (plist-get p :last_build)))
                      (zig-analyzer--view-value
                       (list (cons (zig-analyzer--view-path (plist-get p :root)) 'path) "  "
                             (cons (if build
                                       (format "last build %s: %d files, %d diagnostics"
                                               (format-time-string
                                                "%Y-%m-%d %H:%M:%S"
                                                (/ (plist-get build :at_ms) 1000))
                                               (plist-get build :files)
                                               (plist-get build :diagnostics))
                                     "no build yet")
                                   'comment)))))
                  (zig-analyzer--list (plist-get result :projects))))
    (cons "Single-file roots"
          (mapcar (lambda (r)
                    (zig-analyzer--view-value
                     (list (cons (zig-analyzer--view-path r) 'path)) (list :file r)))
                  (zig-analyzer--list (plist-get result :single_file_roots)))))))

(defun zig-analyzer--render-packages (result)
  "Insert the packages RESULT: the `build.zig.zon' of each workspace root."
  (let ((projects (zig-analyzer--list (plist-get result :projects))))
    (if (null projects)
        (zig-analyzer--view-line (list '("No workspace root has a build.zig.zon" . comment)))
      (cl-loop
       for p in projects
       for i from 1
       do (let ((manifest (plist-get p :manifest))
                (paths (zig-analyzer--list (plist-get p :paths)))
                (deps (zig-analyzer--list (plist-get p :dependencies))))
            (when (> i 1) (zig-analyzer--view-line (list "")))
            (zig-analyzer--view-line
             (list (cons (format "[%d]" i) 'number) " "
                   (cons (zig-analyzer--view-path (plist-get p :root)) 'path))
             (list :file manifest))
            (when (zig-analyzer--nonempty-p (plist-get p :parse_error))
              (zig-analyzer--view-line (list "  " (cons (plist-get p :parse_error) 'error))))
            (zig-analyzer--view-fields
             (list
              (cons "Manifest" (list (zig-analyzer--view-value
                                      (list (cons (zig-analyzer--view-path manifest) 'path))
                                      (list :file manifest))))
              (cons "Name" (or (plist-get p :name) "none"))
              (cons "Version" (or (plist-get p :version) "none"))
              (cons "Fingerprint" (or (plist-get p :fingerprint) "none"))
              (cons "Minimum Zig version" (or (plist-get p :minimum_zig_version) "none"))
              (cons "Paths"
                    (if (equal paths '(""))
                        (list (zig-analyzer--view-value (list '("[every file]" . comment))))
                      (mapcar (lambda (path)
                                (zig-analyzer--view-value (list (cons path 'string))))
                              paths)))))
            (zig-analyzer--view-line (list ""))
            (zig-analyzer--view-line
             (list (cons (format "Dependencies [%d]:" (length deps)) 'title)))
            (if (null deps)
                (zig-analyzer--view-line (list "  " '("none" . comment)))
              (let ((rows (list (list "Dependency" "Kind" "Source" "Hash" "Lazy" "State")))
                    (targets (list nil)))
                (dolist (d deps)
                  (let ((exists (zig-analyzer--true-p (plist-get d :exists)))
                        (lazy (plist-get d :lazy)))
                    (push (list (plist-get d :name)
                                (format "%s" (plist-get d :kind))
                                (or (if (equal (plist-get d :kind) "url")
                                        (plist-get d :url)
                                      (plist-get d :path))
                                    "")
                                (or (plist-get d :hash) "-")
                                (cond ((null lazy) "-")
                                      ((zig-analyzer--true-p lazy) "yes")
                                      (t "no"))
                                (cond ((not exists) "missing")
                                      ((plist-get d :build_zig) "present")
                                      (t "no build.zig")))
                          rows)
                    (push (cond ((plist-get d :manifest) (list :file (plist-get d :manifest)))
                                ((plist-get d :build_zig) (list :file (plist-get d :build_zig)))
                                ((and exists (plist-get d :root)) (list :file (plist-get d :root))))
                          targets)))
                (zig-analyzer--view-table
                 (nreverse rows) "  " '(token type string string comment comment)
                 (nreverse targets)))))))))

(defun zig-analyzer--health-time (at-ms)
  "Return AT-MS, Unix milliseconds, as UTC text."
  (format-time-string "%Y-%m-%d %H:%M:%S UTC" (/ at-ms 1000) t))

(defun zig-analyzer--health-state (project)
  "Return the state text of the health PROJECT."
  (let ((state (plist-get project :state)))
    (concat (pcase state
              ("loaded" "loaded")
              ("building" "loaded, building")
              ("loading" "loading")
              ("failed" "failed")
              ("not_loaded" "not loaded")
              ("disabled" "not loaded (build.enable is off)")
              ("no_build_zig" "no build.zig")
              (_ (format "%s" state)))
            (if (zig-analyzer--true-p (plist-get project :sub_project))
                " (sub-project)" ""))))

(defun zig-analyzer--render-health (health)
  "Insert the summary of the server health result HEALTH.
HEALTH is nil, or a string with the reason, when the server gave no health."
  (if (not (consp health))
      (progn
        (zig-analyzer--view-line
         (list '("Health" . title)
               (format " not available: %s"
                       (or health "the server does not support zig-analyzer/health"))))
        (zig-analyzer--view-line (list "")))
    (let* ((level (plist-get health :level))
           (zig (plist-get health :zig))
           (server (plist-get health :server))
           (build-note
            (concat (if (eq (plist-get zig :matches_build) :json-false)
                        " (differs from the version built with)" "")
                    (if (eq (plist-get zig :supported) :json-false)
                        " (not supported)" ""))))
      (zig-analyzer--view-line (list '("Health" . title)))
      (zig-analyzer--view-fields
       (append
        (list
         (cons "  Status"
               (list (zig-analyzer--view-value
                      (list (cons (format "%s" level)
                                  (pcase level
                                    ("ok" 'string)
                                    ("loading" 'comment)
                                    ("warning" 'number)
                                    (_ 'error)))
                            (format ": %s" (plist-get health :summary))))))
         (cons "  Server" (format "%s (built with zig %s)"
                                  (or (plist-get server :version) "unknown")
                                  (or (plist-get server :built_with_zig) "unknown")))
         (cons "  Zig" (concat (or (plist-get zig :version) "unknown") build-note
                               (if (zig-analyzer--nonempty-p (plist-get zig :path))
                                   (format ", %s" (plist-get zig :path)) "")
                               (if (zig-analyzer--nonempty-p (plist-get zig :lib_dir))
                                   (format ", lib %s" (plist-get zig :lib_dir)) ""))))
        (when (zig-analyzer--nonempty-p (plist-get zig :error))
          (list (cons "  Zig error"
                      (list (zig-analyzer--view-value
                             (list (cons (plist-get zig :error) 'error)))))))
        (list (cons "  Log file" (if (zig-analyzer--nonempty-p (plist-get server :log_file))
                                     (plist-get server :log_file)
                                   "none (stderr only)")))))
      (zig-analyzer--view-line (list ""))
      (zig-analyzer--view-line (list '("Projects" . title)))
      (let ((projects (zig-analyzer--list (plist-get health :projects))))
        (if (null projects)
            (zig-analyzer--view-line (list "  " '("none" . comment)))
          (dolist (project projects)
            (let ((build (plist-get project :last_build))
                  (reason (plist-get project :reason))
                  (files (plist-get project :source_files))
                  (root (plist-get project :root)))
              (zig-analyzer--view-line
               (list "  " (cons (zig-analyzer--view-path root) 'path)
                     "  "
                     (cons (zig-analyzer--health-state project)
                           (if (equal (plist-get project :state) "failed") 'error nil))
                     (if (zig-analyzer--nonempty-p reason) (format ": %s" reason) "")
                     (if (integerp files) (format ", %d source files" files) "")
                     (if (consp build)
                         (format ", last build %s with %d diagnostics in %d files"
                                 (zig-analyzer--health-time (plist-get build :at_ms))
                                 (plist-get build :diagnostics)
                                 (plist-get build :files))
                       ""))
               (list :file root))))))
      (zig-analyzer--view-line (list ""))
      (zig-analyzer--view-line (list '("Problems" . title)))
      (let ((problems (zig-analyzer--list (plist-get health :problems))))
        (if (null problems)
            (zig-analyzer--view-line (list "  " '("none" . comment)))
          (dolist (problem problems)
            (zig-analyzer--view-line
             (list "  "
                   (cons (format "%s (%s%s)" (plist-get problem :severity)
                                 (plist-get problem :source)
                                 (if (zig-analyzer--nonempty-p (plist-get problem :project))
                                     (format " %s" (plist-get problem :project)) ""))
                         (if (equal (plist-get problem :severity) "error") 'error 'number))
                   (format ": %s" (plist-get problem :message)))))))
      (zig-analyzer--view-line (list ""))
      (zig-analyzer--view-line (list '("Recent warnings" . title)))
      (let ((warnings (zig-analyzer--list (plist-get health :warnings))))
        (if (null warnings)
            (zig-analyzer--view-line (list "  " '("none" . comment)))
          (dolist (warning warnings)
            (zig-analyzer--view-line
             (list "  "
                   (cons (zig-analyzer--health-time (plist-get warning :at_ms)) 'comment)
                   (format " (%s): %s" (plist-get warning :source)
                           (plist-get warning :message)))))))
      (zig-analyzer--view-line (list ""))
      (zig-analyzer--view-line (list '("Performance" . title))))))

(defun zig-analyzer--render-status (result &optional health)
  "Insert the server status RESULT after the server HEALTH, when given.
HEALTH is the health result, or a string with why there is none."
  (when health
    (zig-analyzer--render-health health))
  (let ((causes (plist-get result :incomplete_causes))
        (allocator (plist-get result :allocator))
        (max-rss (plist-get result :max_rss_kb))
        (heap (plist-get result :heap_bytes))
        (numbers (lambda (v) (mapconcat #'number-to-string (zig-analyzer--list v) " "))))
    (zig-analyzer--view-fields
     (list
      (cons "Version" (or (plist-get result :version) "unknown"))
      (cons "Revision" (format "%s" (plist-get result :revision)))
      (cons "Files" (format "%s" (plist-get result :files)))
      (cons "Writes" (format "%s" (plist-get result :writes)))
      (cons "Deep verifications" (format "%s" (plist-get result :deep_verifications)))
      (cons "Max RSS" (if (> max-rss 0) (zig-analyzer--bytes (* max-rss 1024)) "unknown"))
      (cons "Heap" (if (> heap 0) (zig-analyzer--bytes heap) "not counted"))
      (cons "InternPool" (format "%d items, %s" (plist-get result :intern_pool_items)
                                 (zig-analyzer--bytes (plist-get result :intern_pool_bytes))))
      (cons "Incomplete" (format "%d by cycles, %d by stack depth, %d by unavailable tools"
                                 (or (plist-get causes :cycle) 0)
                                 (or (plist-get causes :stack) 0)
                                 (or (plist-get causes :unavailable) 0)))))
    (when allocator
      (let ((a (lambda (key) (zig-analyzer--bytes (plist-get allocator key)))))
        (zig-analyzer--view-line (list ""))
        (zig-analyzer--view-line (list '("Allocator" . title)))
        (zig-analyzer--view-fields
         (list
          (cons "  Small" (format "%s (peak %s)" (funcall a :small) (funcall a :peak_small)))
          (cons "  Resident" (funcall a :resident))
          (cons "  Live slots" (funcall a :live_slots))
          (cons "  Retained" (funcall a :retained))
          (cons "  Returned" (funcall a :returned))
          (cons "  Large" (funcall a :large))
          (cons "  Segments" (format "%d (decommits %d, recommits %d)"
                                     (plist-get allocator :segments)
                                     (plist-get allocator :decommits)
                                     (plist-get allocator :recommits)))
          (cons "  Occupancy" (funcall numbers (plist-get allocator :occupancy)))))
        (zig-analyzer--view-line (list ""))
        (zig-analyzer--view-table
         (cons (list "Size" "Pages" "Live" "Allocs" "Occupancy")
               (mapcar (lambda (c)
                         (list (number-to-string (plist-get c :size))
                               (zig-analyzer--bytes (plist-get c :pages))
                               (number-to-string (plist-get c :live))
                               (number-to-string (plist-get c :allocs))
                               (funcall numbers (plist-get c :occupancy))))
                       (zig-analyzer--list (plist-get allocator :classes))))
         "  ")))
    (zig-analyzer--view-line (list ""))
    (zig-analyzer--view-line (list '("Queries" . title) '(" (by total time)" . comment)))
    (zig-analyzer--view-table
     (cons (list "Query" "Runs" "Hits" "Cutoffs" "Total ms" "Self ms" "Max ms"
                 "Memos" "Keys" "Bytes" "Deps" "Incomplete")
           (mapcar (lambda (q)
                     (list (plist-get q :name)
                           (number-to-string (plist-get q :executions))
                           (number-to-string (plist-get q :hits))
                           (number-to-string (plist-get q :cutoffs))
                           (format "%.2f" (plist-get q :total_ms))
                           (format "%.2f" (plist-get q :self_ms))
                           (format "%.2f" (plist-get q :max_ms))
                           (number-to-string (plist-get q :memos))
                           (number-to-string (plist-get q :keys))
                           (zig-analyzer--bytes (plist-get q :bytes))
                           (number-to-string (plist-get q :deps))
                           (number-to-string (plist-get q :incomplete))))
                   (sort (zig-analyzer--list (plist-get result :queries))
                         (lambda (x y)
                           (let ((tx (plist-get x :total_ms)) (ty (plist-get y :total_ms)))
                             (if (/= tx ty) (> tx ty)
                               (string< (plist-get x :name) (plist-get y :name))))))))
     "  " '(token))))

(defun zig-analyzer--render (kind result &optional health)
  "Insert RESULT of the request KIND into the current buffer.
HEALTH is the health of the server, shown with the status."
  (pcase kind
    ('syntaxTree (zig-analyzer--render-syntax-tree result))
    ('moduleGraph (zig-analyzer--render-module-graph result))
    ('fileStatus (zig-analyzer--render-file-status result))
    ('packages (zig-analyzer--render-packages result))
    ('status (zig-analyzer--render-status result health))))

(defun zig-analyzer--byte-position (offset)
  "Return the position of the 0-based byte OFFSET in the current buffer."
  (save-restriction
    (widen)
    (or (byte-to-position (1+ offset)) (point-max))))

(defun zig-analyzer--view-clear-range ()
  "Remove the range highlight of this view from its source buffer."
  (when (overlayp zig-analyzer--view-overlay)
    (delete-overlay zig-analyzer--view-overlay))
  (setq zig-analyzer--view-overlay nil))

(defun zig-analyzer--view-show-range ()
  "Highlight the range of the line at point in the source buffer."
  (zig-analyzer--view-clear-range)
  (let ((target (get-text-property (point) 'zig-analyzer-target))
        (source zig-analyzer--view-source))
    (when (and (eq (car target) :range) (buffer-live-p source))
      (let ((overlay (with-current-buffer source
                       (make-overlay (zig-analyzer--byte-position (nth 1 target))
                                     (zig-analyzer--byte-position (nth 2 target))))))
        (overlay-put overlay 'face 'region)
        (overlay-put overlay 'priority 100)
        (setq zig-analyzer--view-overlay overlay)))))

(defun zig-analyzer-view-follow ()
  "Follow the line at point: open its file, go to its module, or to its range."
  (interactive)
  (let ((target (get-text-property (point) 'zig-analyzer-target)))
    (pcase target
      (`(:file ,file)
       ;; The server reports paths on its own host: reopen them there.
       (let ((remote (file-remote-p default-directory)))
         (find-file-other-window
          (if (and remote (not (file-remote-p file)))
              (concat remote file)
            file))))
      (`(:module ,module)
       (if-let* ((position (alist-get module zig-analyzer--view-modules)))
           (goto-char position)
         (message "zig-analyzer: module %d is not in the graph" module)))
      (`(:range ,start ,_end)
       (let ((source zig-analyzer--view-source))
         (if (not (buffer-live-p source))
             (message "zig-analyzer: the source buffer is gone")
           (let ((position (with-current-buffer source
                             (zig-analyzer--byte-position start))))
             (pop-to-buffer source)
             (when (or (< position (point-min)) (> position (point-max)))
               (widen))
             (goto-char position)))))
      (_ (message "zig-analyzer: nothing to follow on this line")))))

(defun zig-analyzer--view-revert (&rest _)
  "Request and render this view again."
  (when zig-analyzer--view-refresh
    (funcall zig-analyzer--view-refresh)))

(defun zig-analyzer-view-quit (&optional kill)
  "Close this view and remove its range highlight from the source buffer.
With prefix argument KILL, also kill the view buffer, like `quit-window'."
  (interactive "P")
  (zig-analyzer--view-clear-range)
  (quit-window kill))

(defvar zig-analyzer-view-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'zig-analyzer-view-follow)
    (define-key map (kbd "q") #'zig-analyzer-view-quit)
    map)
  "Keymap of `zig-analyzer-view-mode'.")

(define-derived-mode zig-analyzer-view-mode special-mode "zig-analyzer"
  "Major mode of the views of zig-analyzer requests.
\\<zig-analyzer-view-mode-map>\\[zig-analyzer-view-follow] follows the line at point, \
\\[revert-buffer] requests the view again, and \\[quit-window] closes it."
  (setq truncate-lines t)
  (setq-local revert-buffer-function #'zig-analyzer--view-revert)
  (add-hook 'post-command-hook #'zig-analyzer--view-show-range nil t)
  (add-hook 'kill-buffer-hook #'zig-analyzer--view-clear-range nil t)
  (add-hook 'quit-window-hook #'zig-analyzer--view-clear-range nil t))

(defun zig-analyzer--target-live-p (target)
  "Return non-nil when TARGET, a server or lsp-mode workspace, still runs."
  (if (zig-analyzer--lsp-workspace-p target)
      (and (featurep 'lsp-mode)
           (memq (cdr target) (lsp--session-workspaces (lsp-session))))
    (jsonrpc-running-p target)))

(defun zig-analyzer--live-target (target)
  "Return TARGET, or the server that replaced it after a restart.
The replacement is the server of a Zig buffer in the same directory."
  (or (and (zig-analyzer--target-live-p target) target)
      (let ((directory default-directory))
        (cl-some (lambda (buffer)
                   (with-current-buffer buffer
                     (and (derived-mode-p 'zig-mode 'zig-ts-mode)
                          buffer-file-name
                          (file-in-directory-p buffer-file-name directory)
                          (ignore-errors (zig-analyzer--client-target)))))
                 (buffer-list)))
      (user-error "The zig-analyzer server of this view is gone; reopen the view")))

(defun zig-analyzer--request-health (server)
  "Return the health of SERVER, or a string with why it gave none.
Servers without `zig-analyzer/health' answer with an error."
  (condition-case err
      (let ((health (zig-analyzer--request-to server :zig-analyzer/health nil)))
        (if (and (consp health) (plist-get health :summary))
            health
          "the answer is not a health result"))
    (error (error-message-string err))))

(defun zig-analyzer--view-open (server kind title params &optional source)
  "Request KIND from SERVER with PARAMS and render it in the view TITLE.
SOURCE is the buffer the result describes.  Return the view buffer."
  (let ((result (zig-analyzer--request-to
                 server (intern (format ":zig-analyzer/%s" kind)) params))
        (health (and (eq kind 'status) (zig-analyzer--request-health server)))
        (directory (or (ignore-errors
                         (if (zig-analyzer--lsp-workspace-p server)
                             (lsp--workspace-root (cdr server))
                           (project-root (eglot--project server))))
                       default-directory))
        (buffer (get-buffer-create (format "*zig-analyzer %s*" title))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'zig-analyzer-view-mode)
        (zig-analyzer-view-mode))
      (zig-analyzer--view-clear-range)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq default-directory (file-name-as-directory (expand-file-name directory)))
        (setq zig-analyzer--view-server server
              zig-analyzer--view-source source
              zig-analyzer--view-modules nil
              zig-analyzer--view-refresh
              (lambda ()
                (zig-analyzer--view-open
                 (zig-analyzer--live-target server) kind title params source)))
        (zig-analyzer--render kind result health)
        (goto-char (point-min))))
    buffer))

(defun zig-analyzer--show (kind title &optional with-file)
  "Show the view TITLE of the request KIND for the current server.
With WITH-FILE, the request is about the current buffer's file."
  (let* ((server (zig-analyzer--client-target))
         (params (and with-file (zig-analyzer--text-document)))
         (source (and (eq kind 'syntaxTree) (current-buffer))))
    (pop-to-buffer (zig-analyzer--view-open server kind title params source))))

;;;###autoload
(defun zig-analyzer-status ()
  "Show the health of the zig-analyzer server and what it is doing.
The health (zig, projects, problems, recent warnings) comes first, then the
queries and memory."
  (interactive)
  (zig-analyzer--show 'status "status"))

;;;###autoload
(defun zig-analyzer-copy-health-report ()
  "Copy the health report of the zig-analyzer server to the kill ring.
The report has the server and zig versions, the state of each project, the
problems, and the recent warnings, to paste into an issue.  The server writes
the home directory as `~'.  Nothing is copied unless you run this command."
  (interactive)
  (let* ((health (zig-analyzer--request-health (zig-analyzer--client-target)))
         (report (and (consp health) (plist-get health :report))))
    (unless (zig-analyzer--nonempty-p report)
      (user-error "The zig-analyzer server gave no health report: %s"
                  (if (stringp health) health "it has no report")))
    (kill-new report)
    (message "zig-analyzer: copied the health report to the kill ring")))

;;;###autoload
(defun zig-analyzer-file-status ()
  "Show how zig-analyzer treats the current file."
  (interactive)
  (zig-analyzer--show 'fileStatus "file status" t))

;;;###autoload
(defun zig-analyzer-packages ()
  "Show the `build.zig.zon' of each workspace root and its dependencies."
  (interactive)
  (zig-analyzer--show 'packages "packages"))

;;;###autoload
(defun zig-analyzer-syntax-tree ()
  "Show the syntax tree of the current file."
  (interactive)
  (zig-analyzer--show 'syntaxTree "syntax tree" t))

;;;###autoload
(defun zig-analyzer-module-graph ()
  "Show the module graph of the projects of the current server."
  (interactive)
  (zig-analyzer--show 'moduleGraph "module graph"))

;;; Update check

;; The metadata file of the server releases (see docs/features/update-check.md
;; in the zig-analyzer repository): the package reads it to learn whether a
;; newer release exists.  It never installs one; `zig-analyzer-install-server'
;; is the user's choice.

(defcustom zig-analyzer-check-updates t
  "Whether to check for a newer server release after the server starts.
The check reads the release metadata once per session, a few seconds after
the first zig-analyzer server connects, and reports a newer release in the
echo area.  `zig-analyzer-check-for-updates' checks on demand."
  :type 'boolean
  :group 'zig-analyzer)

(defcustom zig-analyzer-update-url
  "https://releases.zig-analyzer.dev/metadata.json"
  "Release metadata that the update check reads."
  :type 'string
  :group 'zig-analyzer)

(defvar zig-analyzer--update-prompted nil
  "The release tags reported in this session.")

(defvar zig-analyzer--update-checking nil
  "Non-nil while an update check is in flight.")

(defvar zig-analyzer--update-scheduled nil
  "Non-nil once the automatic update check is scheduled.")

(defun zig-analyzer--parse-version (version)
  "Return (MAJOR MINOR PATCH PRE-RELEASE) of VERSION, or nil.
A leading `v' and build metadata after `+' are ignored; PRE-RELEASE is the
list of pre-release identifiers."
  (let ((v (string-trim version))
        pre)
    (when (string-prefix-p "v" v)
      (setq v (substring v 1)))
    (when-let* ((plus (string-search "+" v)))
      (setq v (substring v 0 plus)))
    (when-let* ((dash (string-search "-" v)))
      (setq pre (split-string (substring v (1+ dash)) "\\.")
            v (substring v 0 dash)))
    (when (string-match "\\`\\([0-9]+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)\\'" v)
      (list (string-to-number (match-string 1 v))
            (string-to-number (match-string 2 v))
            (string-to-number (match-string 3 v))
            pre))))

(defun zig-analyzer-compare-versions (a b)
  "Compare the versions A and B as SemVer does.
Return a negative number when A is older than B, 0 when they are equal, a
positive number when A is newer, and nil when either is not a version.  A
version with a pre-release (0.2.0-rc.1, 0.2.0-dev) is older than its
release."
  (let ((va (zig-analyzer--parse-version a))
        (vb (zig-analyzer--parse-version b)))
    (when (and va vb)
      (or (cl-loop for x in va
                   for y in vb
                   repeat 3
                   unless (= x y) return (if (< x y) -1 1))
          (let ((pa (nth 3 va))
                (pb (nth 3 vb)))
            (cond
             ((and (null pa) (null pb)) 0)
             ((null pa) 1)
             ((null pb) -1)
             (t
              (catch 'order
                (while (or pa pb)
                  (let ((x (pop pa))
                        (y (pop pb)))
                    (cond
                     ((null x) (throw 'order -1))
                     ((null y) (throw 'order 1)))
                    (let ((xn (string-match-p "\\`[0-9]+\\'" x))
                          (yn (string-match-p "\\`[0-9]+\\'" y)))
                      (cond
                       ((and xn yn)
                        (let ((x (string-to-number x)) (y (string-to-number y)))
                          (unless (= x y) (throw 'order (if (< x y) -1 1)))))
                       ((or xn yn) (throw 'order (if xn -1 1)))
                       ((not (equal x y)) (throw 'order (if (string< x y) -1 1)))))))
                0))))))))

(defun zig-analyzer--parse-metadata (body)
  "Return the latest stable tag in the metadata BODY, or nil."
  (let ((data (ignore-errors
                (let ((json-object-type 'plist)
                      (json-array-type 'list))
                  (json-read-from-string body)))))
    (when (and (listp data)
               (eql (plist-get data :schema) 1)
               (stringp (plist-get data :latest))
               (string-match-p "\\`v[0-9]+\\.[0-9]+\\.[0-9]+[0-9A-Za-z.-]*\\'"
                               (plist-get data :latest)))
      (plist-get data :latest))))

(defun zig-analyzer--fetch (url callback)
  "Fetch URL with curl in the background and call CALLBACK with the body.
CALLBACK gets nil when the download fails."
  (let ((buffer (generate-new-buffer " *zig-analyzer update*"))
        (errors (generate-new-buffer " *zig-analyzer update errors*")))
    (condition-case nil
        (make-process
         :name "zig-analyzer-update"
         :buffer buffer
         :stderr errors
         :noquery t
         :connection-type 'pipe
         :coding 'utf-8
         :command (list "curl" "--silent" "--show-error" "--fail" "--location"
                        "--max-time" "5" url)
         :sentinel
         (lambda (process _event)
           (unless (process-live-p process)
             (let ((body (and (eq (process-status process) 'exit)
                              (zerop (process-exit-status process))
                              (with-current-buffer buffer (buffer-string)))))
               (kill-buffer buffer)
               (when (buffer-live-p errors)
                 (kill-buffer errors))
               (funcall callback body)))))
      (error
       (kill-buffer buffer)
       (kill-buffer errors)
       (funcall callback nil)))))

(defun zig-analyzer--server-version (server)
  "Return the version SERVER reports in its initialize result, or nil.
SERVER is an Eglot server or an lsp-mode target, `(lsp . WORKSPACE)'."
  (let ((version (if (zig-analyzer--lsp-workspace-p server)
                     (and (fboundp 'lsp-workspace-server-version)
                          (lsp-workspace-server-version (cdr server)))
                   (plist-get (eglot--server-info server) :version))))
    (and (zig-analyzer--nonempty-p version) version)))

(defun zig-analyzer--installed-version ()
  "Return the tag of the installed release, or nil."
  (when-let* ((release (cdr (zig-analyzer-installed))))
    ;; <tag>-<arch>-<os>-<optimize>: the tag can contain hyphens.
    (when (string-match "\\`zig-analyzer-\\(v[0-9]+\\.[0-9]+\\.[0-9]+[0-9A-Za-z.-]*\\)-[[:alnum:]_]+-[[:alnum:]_]+-[[:alnum:]_]+\\'"
                        release)
      (match-string 1 release))))

(cl-defun zig-analyzer--check-updates (&key force version url server notify
                                            notify-no-version callback)
  "Check the release metadata for a newer release.
FORCE checks even when `zig-analyzer-check-updates' is nil and reports a
tag that was reported before.  The running version is VERSION, else the
version of SERVER, else that of the installed release.  URL replaces
`zig-analyzer-update-url'.  NOTIFY replaces `message' for the report.
NOTIFY-NO-VERSION reports a missing version.  CALLBACK gets the tag, the
running version, and the outcome: `newer', `up-to-date', `no-data',
`invalid', `no-version', `disabled', `checking', or `reported'."
  (let ((done (lambda (tag current status)
                (when callback (funcall callback tag current status))))
        (report (or notify (lambda (text) (message "zig-analyzer: %s" text)))))
    (cond
     ((and (not force) (not zig-analyzer-check-updates))
      (funcall done nil nil 'disabled))
     (zig-analyzer--update-checking
      (funcall done nil nil 'checking))
     (t
      (let ((current (or version
                         (if server
                             (zig-analyzer--server-version server)
                           (zig-analyzer--installed-version)))))
        (if (not current)
            (progn
              (when notify-no-version
                (funcall report (if server
                                    "the running server reports no version"
                                  "no running server or installed release to check")))
              (funcall done nil nil 'no-version))
          (setq zig-analyzer--update-checking t)
          (zig-analyzer--fetch
           (or url zig-analyzer-update-url)
           (lambda (body)
             (setq zig-analyzer--update-checking nil)
             (let* ((tag (and body (zig-analyzer--parse-metadata body)))
                    (order (and tag (zig-analyzer-compare-versions tag current))))
               (cond
                ((not body) (funcall done nil current 'no-data))
                ((not tag) (funcall done nil current 'invalid))
                ((or (not order) (<= order 0)) (funcall done tag current 'up-to-date))
                ((and (not force) (member tag zig-analyzer--update-prompted))
                 (funcall done tag current 'reported))
                (t
                 (push tag zig-analyzer--update-prompted)
                 (funcall report
                          (format "%s is available (running %s); update it with M-x zig-analyzer-install-server"
                                  tag current))
                 (funcall done tag current 'newer))))))))))))

(defun zig-analyzer--schedule-update-check (server)
  "Check for updates a few seconds after the first zig-analyzer SERVER connects.
For `eglot-connect-hook'; other servers are ignored."
  (when (and (not zig-analyzer--update-scheduled)
             (equal (plist-get (eglot--server-info server) :name) "zig-analyzer"))
    (setq zig-analyzer--update-scheduled t)
    (run-with-timer 5 nil
                    (lambda ()
                      (when (jsonrpc-running-p server)
                        (zig-analyzer--check-updates :server server))))))

(defun zig-analyzer--schedule-lsp-update-check ()
  "Check for updates a few seconds after the first lsp-mode zig-analyzer connects.
For `lsp-after-initialize-hook'; other servers are ignored."
  (when-let* ((workspace (and (not zig-analyzer--update-scheduled)
                              (zig-analyzer--lsp-workspace))))
    (setq zig-analyzer--update-scheduled t)
    (run-with-timer 5 nil
                    (lambda ()
                      (when (memq workspace (lsp--session-workspaces (lsp-session)))
                        (zig-analyzer--check-updates
                         :server (cons 'lsp workspace)))))))

;;;###autoload
(defun zig-analyzer-check-for-updates ()
  "Check now whether a newer zig-analyzer release exists.
The version is that of the server of the current buffer, else that of the
installed release.  Unlike the automatic check, report a newer release even
when it was reported before, and report when the server is up to date."
  (interactive)
  (zig-analyzer--check-updates
   :force t
   :server (ignore-errors (zig-analyzer--client-target))
   :notify-no-version t
   :callback (lambda (tag _current status)
               (pcase status
                 ('up-to-date (message "zig-analyzer: %s is the latest release" tag))
                 ('no-data (message "zig-analyzer: cannot read the release metadata"))
                 ('invalid (message "zig-analyzer: the release metadata is not valid"))
                 ('checking (message "zig-analyzer: an update check is already running"))))))

;;;###autoload
(defun zig-analyzer-reload-workspace ()
  "Rerun build.zig and reload the projects."
  (interactive)
  (zig-analyzer--request :zig-analyzer/reloadWorkspace nil)
  (message "zig-analyzer: reloading the workspace"))

;;;###autoload
(defun zig-analyzer-restart ()
  "Restart the zig-analyzer server of the current buffer."
  (interactive)
  (let ((target (zig-analyzer--client-target))
        (buffer (current-buffer)))
    (if (zig-analyzer--lsp-workspace-p target)
        (lsp-workspace-restart (cdr target))
      (zig-analyzer--restart-server target buffer))))

;;;###autoload
(defun zig-analyzer-show-log ()
  "Show the log buffer of the current server."
  (interactive)
  (if-let* ((workspace (zig-analyzer--lsp-workspace)))
      (if lsp-log-io
          (lsp-workspace-show-log workspace)
        (pop-to-buffer (get-buffer-create "*lsp-log*")))
    (eglot-events-buffer (zig-analyzer--current-server))))

(provide 'zig-analyzer)

;;; zig-analyzer.el ends here
