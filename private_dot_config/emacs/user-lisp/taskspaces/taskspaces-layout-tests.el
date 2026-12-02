;;; taskspaces-layout-tests.el --- ERT tests for taskspaces-layout -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'taskspaces)

(ert-deftest taskspaces-layout-test-hide-foreign-windows-skips-deleted-windows ()
  "Foreign-window cleanup ignores windows deleted during layout changes."
  (let* ((live-window (selected-window))
         (deleted-window (split-window-right)))
    (unwind-protect
        (progn
          (delete-window deleted-window)
          (cl-letf (((symbol-function 'window-list)
                     (lambda (&rest _) (list live-window deleted-window))))
            (taskspaces--hide-foreign-windows)
            (should (window-live-p live-window))))
      (ignore-errors (delete-window deleted-window))
      (ignore-errors (delete-other-windows)))))

(provide 'taskspaces-layout-tests)
;;; taskspaces-layout-tests.el ends here
