;;; ox-substack.el --- Export Org to Substack, with citations as footnotes -*- lexical-binding: t; -*-

;; Version: 1.0
;; Package-Requires: ((emacs "27.1") (org "9.5"))
;; Keywords: outlines, hypermedia, wp

;;; Commentary:

;; An Org export back-end (derived from ox-html) that turns your writing
;; into HTML you can paste straight into the Substack editor.
;;
;; * Citations become footnotes.  These forms are recognised:
;;     - org-cite:      [cite:@key]  [cite:see @key p. 12]  [cite/t:@key]
;;     - org-ref v2/v3: cite:key1,key2   citep:&key   [[cite:&key][pre::post]]
;;     - helm-bibtex's default org format:  [[ebib:key][...]]
;;   Entries are looked up with `bibtex-completion' (helm-bibtex's engine), using
;;   `bibtex-completion-bibliography' plus any #+bibliography: files in the
;;   document.  Notes use Chicago style (`org-substack-note-function').
;;
;; * Footnotes are written so they survive Substack's paste filter, which
;;   keeps ordinary links, <sup> and <sub>, but strips in-page targets and
;;   Substack's own footnote markup (pasting cannot create native Substack
;;   footnotes):
;;     - markers are <sup> numbers, grouped and compressed: 1–3, 2,5,7;
;;     - the notes follow a divider and a "Footnotes" heading, each under its
;;       own small Heading 4 (Substack only anchors headings, levels 1–4),
;;       with the note text in <sub>;
;;     - on the published post each number jumps to its note (#§1), and ↩︎
;;       jumps back to the heading of the section that cited it.
;;
;; * Each source gets one note, numbered by its first citation and reused
;;   afterwards.  A citation with a page or prefix ("see", "p. 12") gets
;;   its own note instead, short-form if the source was already cited.
;;   Ordinary Org footnotes ([fn:: aside]) share the numbering.
;;
;; * Local images are embedded (base64), so they survive the paste, and
;;   image captions are set in <sub>.
;;
;; * Headings become plain <h2>/<h3>/..., with no TOC, section numbers or
;;   wrapper <div>s, and "_" is not treated as a subscript.
;;
;; Usage (Doom; file saved as ~/.doom.d/ox-substack.el):
;;   (after! ox (load! "ox-substack"))
;;
;; C-c C-e h s  writes FILE.substack.html and copies the post to the clipboard
;; as rich text; paste it into the Substack editor.  Clipboard copying uses
;; osascript (macOS), wl-copy (Wayland) or xclip (X11).  Without one, open the
;; file in a browser, select all, copy and paste.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ox-html)
(require 'org-element)
(require 'oc nil t)
(require 'url-util)

(defvar bibtex-completion-bibliography)
(declare-function bibtex-completion-get-entry "bibtex-completion" (entry-key))
(declare-function bibtex-completion-get-value "bibtex-completion" (field entry &optional default))
(declare-function parsebib-clean-TeX-markup "parsebib" (string))
(declare-function org-cite-list-bibliography-files "oc" ())

;;;; Options

(defgroup org-substack nil
  "Export Org documents to Substack."
  :group 'org-export
  :prefix "org-substack-")

(defcustom org-substack-extension ".substack.html"
  "File extension for Substack exports.
Distinct from \".html\" so it doesn't overwrite a normal HTML export."
  :type 'string)

(defcustom org-substack-copy-to-clipboard t
  "When non-nil, also copy the exported post to the clipboard as rich text.
Then you can paste it straight into the Substack editor.  Needs
wl-copy (Wayland) or xclip (X11) on Linux; works out of the box on macOS."
  :type 'boolean)

(defcustom org-substack-embed-images t
  "When non-nil, embed local images in the export as base64 data.
Substack can't read files on your computer, so a pasted <img> pointing
at a local file shows \"can't find this image\".  Embedding puts the
image data itself into the HTML.  Images with http(s) URLs are left alone."
  :type 'boolean)

(defcustom org-substack-caption-subscript t
  "When non-nil, render image captions (#+CAPTION:) in <sub>."
  :type 'boolean)

(defcustom org-substack-notes-heading "Footnotes"
  "Heading placed above the footnotes, or nil for no heading.
For example \"Footnotes\", \"References\" or \"Notes\"."
  :type '(choice (string :tag "Heading text") (const :tag "No heading" nil)))

(defcustom org-substack-backlink-fallback "#top"
  "Back-link target for notes cited before the first heading.
Substack only creates link targets for headings, so a note's back link
\(↩︎) jumps to the heading of the section that cited it.  Citations
before any heading have no such section; their back link uses this
target instead.  \"#top\" matches nothing, which makes Substack go to
the top of the post.  Set to nil for no back link in that case."
  :type '(choice (string :tag "Link target") (const :tag "No back link" nil)))

(defcustom org-substack-note-subscript t
  "When non-nil, render the text of each footnote in <sub> (smaller).
The back link (↩︎) stays full size."
  :type 'boolean)

(defcustom org-substack-note-heading-format "%d"
  "Label of each footnote's small heading; %d is the footnote number.
The label decides the link target, e.g. \"%d\" gives #§1 and
\"Note %d\" gives #§note-1, so make sure no other heading uses it."
  :type 'string)

(defcustom org-substack-top-heading-level 2
  "HTML heading level used for top-level Org headings.
Substack shows the post title separately, so 2 (<h2>) is a sensible default."
  :type 'integer)

(defcustom org-substack-one-note-per-source t
  "When non-nil, each source gets one footnote, reused by later citations.
Notes are numbered by where each source is first cited, and a citation
of several sources gets one marker per source, sorted and compressed
\(1–3, or 2,5,7).  Citations with a prefix or locator (\"see\", \"p. 12\")
still get their own note.  When nil, every citation gets a new
Chicago-style note (full the first time, short afterwards)."
  :type 'boolean)

(defcustom org-substack-short-notes t
  "When non-nil, repeat citations of a source use a short note."
  :type 'boolean)

(defcustom org-substack-punctuation-before-note t
  "When non-nil, move punctuation that follows a citation before the note.
So \"a claim [cite:@key].\" becomes \"a claim.¹\" (Chicago style)."
  :type 'boolean)

(defcustom org-substack-link-references t
  "When non-nil, add a DOI or URL link to full notes when the entry has one."
  :type 'boolean)

(defcustom org-substack-note-function #'org-substack-chicago-note
  "Function that formats one reference as HTML.
It is called with ENTRY (a `bibtex-completion' entry alist), LOCATOR
\(a page string or nil) and SHORTP (non-nil for a repeat citation), and
must return an HTML-escaped string."
  :type 'function)

(defcustom org-substack-org-ref-cite-types
  '("cite" "cite*" "citep" "citep*" "citet" "citet*" "citealt" "citealp"
    "citeauthor" "citeauthor*" "citeyear" "citeyearpar" "citenum"
    "Cite" "Citep" "Citet" "Citealt" "Citealp" "Citeauthor"
    "parencite" "Parencite" "textcite" "Textcite" "autocite" "Autocite"
    "footcite" "footcitetext" "smartcite" "Smartcite" "supercite"
    "nocite" "ebib")
  "Link types treated as citations (org-ref and helm-bibtex/ebib styles)."
  :type '(repeat string))

(defcustom org-substack-textual-cite-types
  '("citet" "citet*" "Citet" "textcite" "Textcite")
  "org-ref link types that put the author's name in the text."
  :type '(repeat string))

(defcustom org-substack-author-cite-types
  '("citeauthor" "citeauthor*" "Citeauthor")
  "org-ref link types that print only the author's name, without a note."
  :type '(repeat string))

;;;; Small helpers

(defun org-substack--nonempty (s)
  "Return S trimmed, or nil when S is nil or blank."
  (when s
    (let ((s (string-trim s)))
      (unless (string-empty-p s) s))))

(defun org-substack--h (s)
  "Escape string S for HTML.  Return nil when S is nil."
  (when s
    (let ((s (replace-regexp-in-string "&" "&amp;" s t t)))
      (setq s (replace-regexp-in-string "<" "&lt;" s t t))
      (setq s (replace-regexp-in-string ">" "&gt;" s t t))
      (replace-regexp-in-string "\"" "&quot;" s t t))))

(defun org-substack--clean (s)
  "Strip TeX markup from BibTeX value S."
  (when s
    (let ((s (if (fboundp 'parsebib-clean-TeX-markup)
                 (parsebib-clean-TeX-markup s)
               s)))
      (setq s (replace-regexp-in-string
               "\\\\\\(?:emph\\|textit\\|textbf\\|textsc\\|textup\\|mkbibquote\\|mkbibemph\\)\\b"
               "" s t t))
      (setq s (replace-regexp-in-string "\\\\&" "&" s t t))
      (setq s (replace-regexp-in-string "[{}]" "" s t t))
      (setq s (replace-regexp-in-string "---" "—" s t t))
      (setq s (replace-regexp-in-string "--" "–" s t t))
      (setq s (replace-regexp-in-string "~" " " s t t))
      (setq s (replace-regexp-in-string "[[:space:]]+" " " s t t))
      (org-substack--nonempty s))))

(defun org-substack--field (field entry)
  "Cleaned value of FIELD in ENTRY, or nil."
  (org-substack--clean (bibtex-completion-get-value field entry)))

(defun org-substack--raw (field entry)
  "Raw (uncleaned) value of FIELD in ENTRY, or nil."
  (org-substack--nonempty (bibtex-completion-get-value field entry)))

(defun org-substack--join (parts &optional sep)
  "Join the non-empty strings in PARTS with SEP (default \", \")."
  (let ((parts (delq nil (mapcar #'org-substack--nonempty parts))))
    (when parts (string-join parts (or sep ", ")))))

(defun org-substack--join-and (items)
  "Join ITEMS as \"A\", \"A and B\" or \"A, B, and C\"."
  (pcase (length items)
    (0 nil)
    (1 (car items))
    (2 (concat (car items) " and " (cadr items)))
    (_ (concat (string-join (butlast items) ", ") ", and " (car (last items))))))

;;;; Names

(defun org-substack--split-names (raw)
  "Split a BibTeX name list RAW on \" and \" outside braces."
  (let ((depth 0) (start 0) (i 0) (len (length raw)) out)
    (while (< i len)
      (let ((c (aref raw i)))
        (cond ((eq c ?{) (cl-incf depth))
              ((eq c ?}) (cl-decf depth))
              ((and (= depth 0)
                    (memq c '(?\s ?\t ?\n))
                    (string-match "[[:space:]]+and[[:space:]]+" raw i)
                    (= (match-beginning 0) i))
               (push (substring raw start i) out)
               (setq start (match-end 0)
                     i (1- (match-end 0))))))
      (cl-incf i))
    (push (substring raw start) out)
    (delq nil (mapcar #'org-substack--nonempty (nreverse out)))))

(defun org-substack--parse-names (raw)
  "Parse BibTeX names RAW into a list of (FULL-NAME . LAST-NAME).
The symbol `others' stands for \"and others\"."
  (when raw
    (mapcar
     (lambda (n)
       (cond
        ((string= n "others") (cons 'others nil))
        ;; {Corporate Author}: keep as a single unit.
        ((string-match-p "\\`{.*}\\'" n)
         (let ((c (org-substack--clean n))) (cons c c)))
        (t
         (let ((parts (mapcar #'org-substack--clean (split-string n ","))))
           (pcase (length parts)
             (1 (let ((words (split-string (or (car parts) ""))))
                  (cons (string-join words " ") (car (last words)))))
             (2 (cons (org-substack--join (list (nth 1 parts) (nth 0 parts)) " ")
                      (nth 0 parts)))
             (_ (cons (concat (org-substack--join (list (nth 2 parts) (nth 0 parts)) " ")
                              (if (nth 1 parts) (concat ", " (nth 1 parts)) ""))
                      (nth 0 parts))))))))
     (org-substack--split-names raw))))

(defun org-substack--names-string (names short)
  "Format NAMES (from `org-substack--parse-names') for a note.
With SHORT non-nil, use last names only.  Four or more names use et al."
  (let* ((others (assq 'others names))
         (real (seq-remove (lambda (n) (eq (car n) 'others)) names))
         (strs (delq nil (mapcar (if short #'cdr #'car) real))))
    (cond ((null strs) nil)
          ((or others (> (length strs) 3)) (concat (car strs) " et al."))
          (t (org-substack--join-and strs)))))

(defun org-substack--entry-names (entry short)
  "Authors (or editors) of ENTRY as a string; SHORT means last names only."
  (or (org-substack--names-string
       (org-substack--parse-names (org-substack--raw "author" entry)) short)
      (org-substack--names-string
       (org-substack--parse-names (org-substack--raw "editor" entry)) short)))

;;;; Chicago-style notes

(defconst org-substack--bookish-types
  '("book" "mvbook" "collection" "mvcollection" "proceedings" "mvproceedings"
    "report" "techreport" "manual" "booklet")
  "Entry types whose titles are italicised rather than quoted.")

(defun org-substack--doi-or-url (entry)
  "Return a DOI URL or the URL of ENTRY, or nil."
  (let ((doi (org-substack--raw "doi" entry))
        (url (org-substack--raw "url" entry)))
    (cond (doi (concat "https://doi.org/"
                       (replace-regexp-in-string
                        "\\`\\(?:https?://\\(?:dx\\.\\)?doi\\.org/\\|doi:\\)" "" doi)))
          (url url))))

(defun org-substack-chicago-note (entry locator shortp)
  "Format ENTRY as a Chicago-style note in HTML.
LOCATOR is a page reference or nil.  SHORTP selects the short form."
  (let* ((f (lambda (field) (org-substack--field field entry)))
         (type (downcase (or (bibtex-completion-get-value "=type=" entry) "misc")))
         (bookish (member type org-substack--bookish-types))
         (title (let ((ti (funcall f "title")) (st (funcall f "subtitle")))
                  (if (and ti st) (concat ti ": " st) ti)))
         (fmt-title (lambda (s)
                      (when s
                        (if bookish
                            (format "<em>%s</em>" (org-substack--h s))
                          (format "“%s”" (org-substack--h s))))))
         (year (or (funcall f "year")
                   (let ((d (funcall f "date")))
                     (and d (substring d 0 (min 4 (length d)))))))
         (loc (org-substack--h locator)))
    (if shortp
        (org-substack--join
         (list (org-substack--h (org-substack--entry-names entry t))
               (funcall fmt-title
                        (or (funcall f "shorttitle")
                            (and title (string-trim (car (split-string title ":"))))))
               loc))
      (let* ((authors (org-substack--names-string
                       (org-substack--parse-names (org-substack--raw "author" entry)) nil))
             (editors-list (org-substack--parse-names (org-substack--raw "editor" entry)))
             (editors (org-substack--names-string editors-list nil))
             (who (cond (authors (org-substack--h authors))
                        ((and editors (not (member type '("incollection" "inbook" "inproceedings"))))
                         (concat (org-substack--h editors)
                                 (if (> (length editors-list) 1) ", eds." ", ed.")))))
             (place (or (funcall f "address") (funcall f "location")))
             (publisher (or (funcall f "publisher") (funcall f "institution")))
             (pub (org-substack--join
                   (list (org-substack--join (list (org-substack--h place)
                                                   (org-substack--h publisher))
                                             ": ")
                         (org-substack--h year))))
             (pages (org-substack--h (funcall f "pages")))
             (link (when org-substack-link-references
                     (let ((u (org-substack--doi-or-url entry)))
                       (when u (format "<a href=\"%s\">%s</a>"
                                       (org-substack--h u) (org-substack--h u))))))
             (parts
              (pcase type
                ("article"
                 (let ((journal (or (funcall f "journal") (funcall f "journaltitle"))))
                   (list who
                         (funcall fmt-title title)
                         (concat (when journal (format "<em>%s</em>" (org-substack--h journal)))
                                 (let ((v (funcall f "volume"))) (when v (concat " " (org-substack--h v))))
                                 (let ((n (funcall f "number"))) (when n (concat ", no. " (org-substack--h n))))
                                 (when year (format " (%s)" (org-substack--h year)))
                                 (let ((p (or loc pages))) (when p (concat ": " p)))))))
                ((or "incollection" "inbook" "inproceedings" "conference" "chapter")
                 (let ((book (funcall f "booktitle")))
                   (list who
                         (funcall fmt-title title)
                         (concat (when book (format "in <em>%s</em>" (org-substack--h book)))
                                 (when editors (concat ", ed. " (org-substack--h editors)))
                                 (when pub (format " (%s)" pub)))
                         (or loc pages))))
                ((or "phdthesis" "mastersthesis" "thesis")
                 (list who
                       (concat (funcall fmt-title title)
                               (let ((d (org-substack--join
                                         (list (pcase type
                                                 ("phdthesis" "PhD diss.")
                                                 ("mastersthesis" "Master’s thesis")
                                                 (_ (org-substack--h (funcall f "type"))))
                                               (org-substack--h (or (funcall f "school")
                                                                    (funcall f "institution")))
                                               (org-substack--h year)))))
                                 (when d (format " (%s)" d))))
                       loc))
                (_
                 (if bookish
                     (list who
                           (concat (funcall fmt-title title)
                                   (when pub (format " (%s)" pub)))
                           loc)
                   (list who
                         (funcall fmt-title title)
                         (org-substack--h (or (funcall f "howpublished")
                                              (funcall f "journaltitle")
                                              (funcall f "organization")
                                              (funcall f "publisher")
                                              (funcall f "institution")))
                         (org-substack--h (or (funcall f "date") year))
                         loc))))))
        (org-substack--join (append parts (list link)))))))

;;;; Turning citations into footnotes

(defvar org-substack--entry-cache nil
  "Hash table of BibTeX entries looked up during one export.")

(defvar org-substack--defined nil
  "Hash table of sources that already have a shared footnote.")

(defvar org-substack--missing nil
  "Keys that could not be found during one export.")

(defun org-substack--entry (key)
  "Return the `bibtex-completion' entry for KEY, or nil."
  (let ((cached (gethash key org-substack--entry-cache 'none)))
    (if (not (eq cached 'none))
        cached
      (puthash key
               (condition-case nil (bibtex-completion-get-entry key) (error nil))
               org-substack--entry-cache))))

(defun org-substack--bibliography ()
  "Bibliography files: document #+bibliography: files plus helm-bibtex's."
  (let ((local (and (fboundp 'org-cite-list-bibliography-files)
                    (ignore-errors (org-cite-list-bibliography-files))))
        (global (and (boundp 'bibtex-completion-bibliography)
                     bibtex-completion-bibliography)))
    (delete-dups (append local (if (listp global) global (list global))))))

(defun org-substack--locator (s)
  "Clean a citation suffix S into a locator such as \"p. 12\"."
  (when s
    (org-substack--nonempty
     (replace-regexp-in-string "\\`[[:space:],;]+" "" s))))

(defun org-substack--fix-quotes (s)
  "Move commas and periods inside closing quotes in S (American style)."
  (let ((s (replace-regexp-in-string "”\\([.,]\\)" "\\1”" s)))
    (replace-regexp-in-string "\\([?!]\\)[.,]”" "\\1”" s)))

(defun org-substack--note-html (cit seen)
  "Build the HTML note text for citation plist CIT.
SEEN is a hash table of keys already cited (for short notes)."
  (let* ((refs (plist-get cit :refs))
         (n (length refs))
         (gsuffix (org-substack--locator (plist-get cit :suffix)))
         (gprefix (org-substack--nonempty (plist-get cit :prefix)))
         (notes
          (mapcar
           (lambda (r)
             (let* ((key (plist-get r :key))
                    (entry (org-substack--entry key))
                    (loc (or (org-substack--locator (plist-get r :suffix))
                             (and (= n 1) gsuffix)))
                    (shortp (and org-substack-short-notes (gethash key seen)))
                    (prefix (org-substack--nonempty (plist-get r :prefix))))
               (puthash key t seen)
               (unless entry (push key org-substack--missing))
               (concat (when prefix (concat (org-substack--h prefix) " "))
                       (if entry
                           (funcall org-substack-note-function entry loc shortp)
                         (format "<strong>[missing reference: %s]</strong>"
                                 (org-substack--h key))))))
           refs))
         (note (mapconcat (lambda (s) (replace-regexp-in-string "\\.\\'" "" (or s "")))
                          notes "; ")))
    (when gprefix (setq note (concat (org-substack--h gprefix) " " note)))
    (when (and gsuffix (> n 1)) (setq note (concat note ", " (org-substack--h gsuffix))))
    ;; Capitalise the first letter ("see ..." -> "See ...").
    (when (and (> (length note) 0) (string-match-p "\\`[[:lower:]]" note))
      (setq note (concat (upcase (substring note 0 1)) (substring note 1))))
    (org-substack--fix-quotes (concat note "."))))

(defun org-substack--snippet (html)
  "Wrap HTML in an Org export snippet that is safe inside a footnote or table."
  (if (or (null html) (string-empty-p html))
      ""
    (let ((s (replace-regexp-in-string "[\n\r]+" " " html t t)))
      (setq s (replace-regexp-in-string "@" "&#64;" s t t))
      (setq s (replace-regexp-in-string "\\[" "&#91;" s t t))
      (setq s (replace-regexp-in-string "\\]" "&#93;" s t t))
      (setq s (replace-regexp-in-string "|" "&#124;" s t t))
      (concat "@@html:" s "@@"))))

(defun org-substack--names-for-refs (refs)
  "Last names of the authors of REFS, for textual and author-only citations."
  (org-substack--join-and
   (mapcar (lambda (r)
             (let ((e (org-substack--entry (plist-get r :key))))
               (or (and e (org-substack--entry-names e t))
                   (plist-get r :key))))
           refs)))

(defun org-substack--plain-cite-p (cit)
  "Non-nil if citation CIT has no prefix, suffix or locator anywhere."
  (and (not (org-substack--nonempty (plist-get cit :prefix)))
       (not (org-substack--nonempty (plist-get cit :suffix)))
       (seq-every-p (lambda (r)
                      (and (not (org-substack--nonempty (plist-get r :prefix)))
                           (not (org-substack--nonempty (plist-get r :suffix)))))
                    (plist-get cit :refs))))

(defun org-substack--fn-label (key)
  "Org footnote label for the shared note of citation KEY."
  (concat "cite-" (replace-regexp-in-string "[^[:alnum:]_-]" "_" key)))

(defun org-substack--shared-notes (cit seen)
  "Org footnote markup for CIT: one named, reusable footnote per source.
SEEN records cited keys."
  (mapconcat
   (lambda (r)
     (let* ((key (plist-get r :key))
            (label (org-substack--fn-label key)))
       (if (gethash key org-substack--defined)
           (format "[fn:%s]" label)
         (puthash key t org-substack--defined)
         (puthash key t seen)
         ;; Full reference: format with a fresh table so it's never short.
         (format "[fn:%s:%s]" label
                 (org-substack--snippet
                  (org-substack--note-html (list :refs (list r))
                                           (make-hash-table :test #'equal)))))))
   (plist-get cit :refs) ""))

(defun org-substack--edit (cit seen)
  "Return (BEG END REPLACEMENT) for citation plist CIT."
  (let ((beg (plist-get cit :begin))
        (end (plist-get cit :end))
        (mode (plist-get cit :mode))
        (in-fn (plist-get cit :in-footnote)))
    (pcase mode
      ('nocite (list beg end ""))
      ('author (list beg end (org-substack--snippet
                              (org-substack--h (org-substack--names-for-refs
                                                (plist-get cit :refs))))))
      (_
       (let ((names (when (eq mode 'textual)
                      (org-substack--snippet
                       (org-substack--h (org-substack--names-for-refs (plist-get cit :refs)))))))
         (if in-fn
             ;; Already inside a footnote: Org cannot nest footnotes, so
             ;; put the reference in parentheses instead.
             (let ((note (org-substack--note-html cit seen)))
               (list beg end
                     (concat (when names (concat names " "))
                             (org-substack--snippet
                              (concat "(" (replace-regexp-in-string "\\.\\'" "" note) ")")))))
           (let ((punct ""))
             ;; "claim [cite:@x]" -> "claim[fn]" (drop the space before the marker).
             (when (eq mode 'normal)
               (save-excursion
                 (goto-char beg)
                 (skip-chars-backward " \t")
                 (unless (bolp) (setq beg (point)))))
             (when (and org-substack-punctuation-before-note
                        (memq (char-after end) '(?. ?, ?\; ?: ?! ??)))
               (setq punct (string (char-after end))
                     end (1+ end)))
             (list beg end
                   (concat names punct
                           (if (and org-substack-one-note-per-source
                                    (org-substack--plain-cite-p cit))
                               (org-substack--shared-notes cit seen)
                             (concat "[fn:: "
                                     (org-substack--snippet (org-substack--note-html cit seen))
                                     "]")))))))))))

(defun org-substack--interpret (secondary)
  "Turn an Org secondary string SECONDARY into plain text."
  (when secondary
    (org-substack--nonempty (org-element-interpret-data secondary))))

(defun org-substack--from-org-cite (cit)
  "Convert org-cite citation object CIT into a citation plist."
  (let* ((style (car (split-string (or (org-element-property :style cit) "") "/")))
         (refs (mapcar (lambda (r)
                         (list :key (org-element-property :key r)
                               :prefix (org-substack--interpret (org-element-property :prefix r))
                               :suffix (org-substack--interpret (org-element-property :suffix r))))
                       (org-element-contents cit))))
    (list :begin (org-element-property :begin cit)
          :end (- (org-element-property :end cit)
                  (or (org-element-property :post-blank cit) 0))
          :refs refs
          :prefix (org-substack--interpret (org-element-property :prefix cit))
          :suffix (org-substack--interpret (org-element-property :suffix cit))
          :mode (cond ((member "*" (mapcar (lambda (r) (plist-get r :key)) refs)) 'nocite)
                      ((member style '("t" "text")) 'textual)
                      ((member style '("a" "author")) 'author)
                      ((member style '("n" "nocite")) 'nocite)
                      (t 'normal)))))

(defun org-substack--parse-org-ref-path (path)
  "Parse an org-ref link PATH into (REFS GLOBAL-PREFIX GLOBAL-SUFFIX)."
  (if (string-match-p "&" path)
      ;; org-ref v3: "common pre;pre &key1 post;&key2;common post"
      (let (refs gpre gsuf)
        (dolist (seg (split-string path ";"))
          (if (string-match "\\`\\(.*?\\)&\\([^[:space:]]+\\)\\(.*\\)\\'" seg)
              (push (list :key (match-string 2 seg)
                          :prefix (org-substack--nonempty (match-string 1 seg))
                          :suffix (org-substack--nonempty (match-string 3 seg)))
                    refs)
            (if refs (setq gsuf (org-substack--nonempty seg))
              (setq gpre (org-substack--nonempty seg)))))
        (list (nreverse refs) gpre gsuf))
    ;; org-ref v2 / ebib: "key1,key2"
    (list (mapcar (lambda (k) (list :key k))
                  (split-string path "," t "[[:space:]]+"))
          nil nil)))

(defun org-substack--org-ref-regexp ()
  "Regexp matching org-ref and ebib citation links."
  (let ((types (regexp-opt org-substack-org-ref-cite-types))
        (key "&?[[:alnum:]_:./+-]+"))
    (concat
     ;; [[type:path]] or [[type:path][description]]
     "\\[\\[\\(?1:" types "\\):\\(?2:[^]]+\\)\\]\\(?:\\[\\(?3:[^]]*\\)\\]\\)?\\]"
     "\\|"
     ;; plain type:key1,key2 / type:&key1;&key2
     "\\(?4:" types "\\):\\(?5:" key "\\(?:[,;]" key "\\)*\\)")))

(defun org-substack--in-ranges (beg end ranges)
  "Non-nil if BEG..END overlaps any (START . STOP) in RANGES."
  (seq-some (lambda (r) (and (< beg (cdr r)) (> end (car r)))) ranges))

(defun org-substack--org-ref-citations (skip)
  "Find org-ref/ebib citations in the buffer, ignoring regions in SKIP."
  (let ((re (org-substack--org-ref-regexp))
        (case-fold-search nil)
        acc)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward re nil t)
        (let* ((beg (match-beginning 0))
               (end (match-end 0))
               (bracket (match-beginning 1))
               (type (or (match-string 1) (match-string 4)))
               (path (or (match-string 2) (match-string 5)))
               (desc (match-string 3)))
          (unless bracket
            ;; Don't swallow sentence punctuation after "cite:key."
            (when (string-match "[.:]+\\'" path)
              (setq end (- end (- (length path) (match-beginning 0)))
                    path (substring path 0 (match-beginning 0)))))
          (when (and (org-substack--nonempty path)
                     (or bracket
                         (let ((c (char-before beg)))
                           (or (null c)
                               (not (string-match-p "[[:alnum:]_/@&-]" (string c))))))
                     (not (org-substack--in-ranges beg end skip)))
            (pcase-let ((`(,refs ,gpre ,gsuf) (org-substack--parse-org-ref-path path)))
              (when (and desc (not (equal type "ebib")))
                (if (string-match "\\`\\(.*?\\)::\\(.*\\)\\'" desc)
                    (setq gpre (or (org-substack--nonempty (match-string 1 desc)) gpre)
                          gsuf (or (org-substack--nonempty (match-string 2 desc)) gsuf))
                  (setq gsuf (or (org-substack--nonempty desc) gsuf))))
              (when refs
                (push (list :begin beg :end end :refs refs :prefix gpre :suffix gsuf
                            :mode (cond ((member type org-substack-textual-cite-types) 'textual)
                                        ((member type org-substack-author-cite-types) 'author)
                                        ((member type '("nocite" "Nocite")) 'nocite)
                                        (t 'normal)))
                      acc)))))))
    acc))

(defconst org-substack--skip-types
  '(code verbatim src-block example-block export-block fixed-width
    inline-src-block comment comment-block keyword export-snippet
    latex-environment latex-fragment)
  "Org element types inside which citations are left alone.")

(defun org-substack--collect-citations ()
  "Return all citations in the current buffer, sorted by position."
  (let* ((tree (org-element-parse-buffer))
         (range (lambda (e) (cons (org-element-property :begin e)
                                  (org-element-property :end e))))
         (skip (org-element-map tree org-substack--skip-types range))
         (footnotes (org-element-map tree '(footnote-definition footnote-reference)
                      (lambda (e)
                        (when (or (eq (org-element-type e) 'footnote-definition)
                                  (eq (org-element-property :type e) 'inline))
                          (funcall range e)))))
         (org-cites (org-element-map tree 'citation #'org-substack--from-org-cite))
         (taken (mapcar (lambda (c) (cons (plist-get c :begin) (plist-get c :end))) org-cites))
         (all (append org-cites (org-substack--org-ref-citations (append skip taken)))))
    (dolist (c all)
      (setq c (plist-put c :in-footnote
                         (org-substack--in-ranges (plist-get c :begin)
                                                  (1+ (plist-get c :begin))
                                                  footnotes))))
    (sort all (lambda (a b) (< (plist-get a :begin) (plist-get b :begin))))))

(defun org-substack--before-parsing (backend)
  "Replace citations with footnotes when exporting with a Substack BACKEND.
Runs in the temporary export buffer, so your file is never modified."
  (when (and backend (org-export-derived-backend-p backend 'substack))
    (let ((cites (org-substack--collect-citations)))
      (when cites
        (unless (require 'bibtex-completion nil t)
          (user-error "ox-substack: citations found but `bibtex-completion' (helm-bibtex) is not available"))
        (let* ((bibtex-completion-bibliography (org-substack--bibliography))
               (org-substack--entry-cache (make-hash-table :test #'equal))
               (org-substack--missing nil)
               (org-substack--defined (make-hash-table :test #'equal))
               (seen (make-hash-table :test #'equal))
               ;; Compute in document order (first vs. repeat citations),
               ;; then apply from the end so positions stay valid.
               (edits (mapcar (lambda (c) (org-substack--edit c seen)) cites)))
          (dolist (e (nreverse edits))
            (pcase-let ((`(,beg ,end ,text) e))
              (goto-char beg)
              (delete-region beg end)
              (insert text)))
          (when org-substack--missing
            (display-warning
             'ox-substack
             (format "No BibTeX entry found for: %s"
                     (string-join (delete-dups (reverse org-substack--missing)) ", "))
             :warning)))))
    ;; The notes replace the bibliography, so drop #+print_bibliography:.
    (save-excursion
      (goto-char (point-min))
      (let ((case-fold-search t))
        (while (re-search-forward "^[ \t]*#\\+print_bibliography:.*\n?" nil t)
          (replace-match "" t t))))))

(if (boundp 'org-export-before-parsing-functions)
    (add-hook 'org-export-before-parsing-functions #'org-substack--before-parsing)
  (add-hook 'org-export-before-parsing-hook #'org-substack--before-parsing))

;;;; Transcoders

(defun org-substack--slug (html)
  "Turn heading text HTML into a Substack heading anchor (#§kebab-case)."
  (let* ((s (downcase html))
         (s (replace-regexp-in-string "<[^>]*>" "" s))
         (s (replace-regexp-in-string "&[#[:alnum:]]+;" "" s))
         (s (replace-regexp-in-string "[^[:alnum:][:space:]-]" "" s))
         (s (string-trim s)))
    (concat "#§" (replace-regexp-in-string "[[:space:]]+" "-" s))))

(defun org-substack--notes-level ()
  "Heading level of the notes heading (at most 4, so Substack anchors it)."
  (max 1 (min 4 org-substack-top-heading-level)))

(defconst org-substack--note-heading-level 4
  "Heading level of each note's own heading.
Substack only creates link targets for heading levels 1-4, so 4 is the
smallest that works.")

(defun org-substack--footnote-reference (footnote-reference _contents info)
  "Transcode FOOTNOTE-REFERENCE as a linked <sup> number.
Adjacent references ([fn:a][fn:b][fn:c]) are drawn together by the
first one, sorted and compressed (1–3, 2,5,7); the rest draw nothing.
INFO is the export communication channel."
  (let ((run (org-substack--fn-run footnote-reference info)))
    (if (null run)
        ""
      (format "<sup>%s</sup>"
              (mapconcat
               (lambda (item) (org-substack--fn-marker (car item) (cdr item)))
               (org-substack--marker-items
                (org-substack--compress
                 (mapcar (lambda (r) (org-export-get-footnote-number r info)) run)))
               "")))))

(defun org-substack--fn-run (ref info)
  "Return the run of adjacent footnote references that REF starts.
Return nil if REF directly follows another footnote reference (it is
then drawn as part of that earlier run).  INFO is the channel."
  (let ((prev (org-export-get-previous-element ref info)))
    (unless (and (eq (org-element-type prev) 'footnote-reference)
                 (zerop (or (org-element-property :post-blank prev) 0)))
      (let ((run (list ref)) (cur ref) next)
        (while (and (zerop (or (org-element-property :post-blank cur) 0))
                    (setq next (org-export-get-next-element cur info))
                    (eq (org-element-type next) 'footnote-reference))
          (push next run)
          (setq cur next))
        (nreverse run)))))

(defun org-substack--compress (nums)
  "Sort NUMS, drop duplicates, and group consecutive numbers.
Return a list of (FIRST . LAST) pairs, e.g. (2 1 3 7) -> ((1 . 3) (7 . 7))."
  (let (groups)
    (dolist (n (sort (delete-dups (copy-sequence nums)) #'<))
      (if (and groups (= n (1+ (cdar groups))))
          (setcdr (car groups) n)
        (push (cons n n) groups)))
    (nreverse groups)))

(defun org-substack--marker-items (groups)
  "Turn compressed GROUPS into (NUMBER . TRAILING-SEPARATOR) items.
Each separator belongs to the number before it, so it sits inside that
number's link: ((1 . 3) (7 . 7)) -> ((1 . \"–\") (3 . \",\") (7 . \"\"))."
  (let ((items '()) (last-group (car (last groups))))
    (dolist (g groups)
      (let* ((a (car g)) (b (cdr g))
             (group-items (cond ((= a b) (list (cons a "")))
                                ((= b (1+ a)) (list (cons a ",") (cons b "")))
                                (t (list (cons a "–") (cons b ""))))))
        ;; Comma between groups goes on the group's last number.
        (unless (eq g last-group)
          (setcdr (car (last group-items)) ","))
        (setq items (append items group-items))))
    items))

(defun org-substack--fn-marker (n &optional suffix)
  "Number N followed by SUFFIX (e.g. \",\" or \"–\"), linked to note N.
Both are inside one link, so the underline is continuous."
  (format "<a href=\"%s\">%d%s</a>"
          (org-substack--slug (format org-substack-note-heading-format n))
          n (or suffix "")))

(defun org-substack--footnote-backlink (n info)
  "Back-link target for footnote N: the heading of the section that first
cites it, or `org-substack-backlink-fallback' if that citation comes
before any heading.  INFO is the export communication channel."
  (let* ((ref (org-element-map (plist-get info :parse-tree) 'footnote-reference
                (lambda (r)
                  (and (org-export-footnote-first-reference-p r info)
                       (eql (org-export-get-footnote-number r info) n)
                       r))
                info t))
         (hl (and ref (org-export-get-parent-headline ref))))
    (if hl
        (org-substack--slug (org-export-data (org-element-property :title hl) info))
      org-substack-backlink-fallback)))

(defun org-substack--subscript-paragraphs (html)
  "Wrap the contents of every <p> in HTML in <sub>."
  (let ((html (replace-regexp-in-string "<p\\(\\s-[^>]*\\)?>" "\\&<sub>" html t)))
    (replace-regexp-in-string "</p>" "</sub></p>" html t t)))

(defun org-substack--footnote-section (info)
  "Return a divider, the notes heading and the footnotes.
Each note gets a small heading (its link target), then its text, then a
back link.  INFO is the export communication channel."
  (let ((defs (org-export-collect-footnote-definitions info))
        (lvl org-substack--note-heading-level))
    (when defs
      (concat
       "<hr>\n"
       (when org-substack-notes-heading
         (format "<h%d>%s</h%d>\n" (org-substack--notes-level)
                 (org-substack--h org-substack-notes-heading)
                 (org-substack--notes-level)))
       (mapconcat
        (lambda (definition)
          (pcase-let ((`(,n ,_label ,def) definition))
            (let* ((body (org-trim (org-export-data def info)))
                   (inline (not (org-element-map def org-element-all-elements
                                  #'identity nil t)))
                   (body (if inline (format "<p>%s</p>" body) body))
                   (body (if org-substack-note-subscript
                             (org-substack--subscript-paragraphs body)
                           body))
                   (back (org-substack--footnote-backlink n info))
                   (back-link (when back (format " <a href=\"%s\">↩︎</a>" back))))
              (concat
               (format "<h%d><sub>%s</sub></h%d>\n" lvl
                       (org-substack--h (format org-substack-note-heading-format n))
                       lvl)
               (cond ((null back-link) body)
                     ((string-match "</p>[ \t\n]*\\'" body)
                      (concat (substring body 0 (match-beginning 0)) back-link "</p>"))
                     (t (concat body "<p>" back-link "</p>")))
               "\n"))))
        defs "")))))

(defun org-substack--inner-template (contents info)
  "Return body CONTENTS followed by the footnotes.  INFO is the channel."
  (concat contents (org-substack--footnote-section info)))

(defun org-substack--headline (headline contents info)
  "Transcode HEADLINE as a plain <hN> followed by CONTENTS.  INFO is the channel."
  (unless (org-element-property :footnote-section-p headline)
    (let ((level (max 1 (min 6 (+ (org-export-get-relative-level headline info)
                                  org-substack-top-heading-level -1))))
          (title (org-export-data (org-element-property :title headline) info)))
      (format "<h%d>%s</h%d>\n%s" level title level (or contents "")))))

(defun org-substack--paragraph (paragraph contents info)
  "Transcode PARAGRAPH like ox-html, with image captions in <sub>.
CONTENTS and INFO are as in `org-html-paragraph'."
  (if (not org-substack-caption-subscript)
      (org-html-paragraph paragraph contents info)
    ;; ox-html passes a standalone image's caption to
    ;; `org-html--wrap-image' as its third argument; wrap it on the way.
    (let ((orig (symbol-function 'org-html--wrap-image)))
      (cl-letf (((symbol-function 'org-html--wrap-image)
                 (lambda (contents info &rest rest)
                   (let ((caption (car rest)))
                     (apply orig contents info
                            (if (org-string-nw-p caption)
                                (format "<sub>%s</sub>" caption)
                              caption)
                            (cdr rest))))))
        (org-html-paragraph paragraph contents info)))))

(defun org-substack--section (_section contents _info)
  "Return section CONTENTS without ox-html's wrapper <div>."
  (or contents ""))

;;;; Images

(defconst org-substack--image-types
  '(("png" . "image/png") ("jpg" . "image/jpeg") ("jpeg" . "image/jpeg")
    ("gif" . "image/gif") ("webp" . "image/webp") ("svg" . "image/svg+xml"))
  "Image file extensions that can be embedded, with their MIME types.")

(defun org-substack--data-uri (file)
  "Return FILE as a base64 data: URI, or nil if it can't be embedded."
  (let ((mime (cdr (assoc (downcase (or (file-name-extension file) ""))
                          org-substack--image-types))))
    (when (and mime (file-readable-p file))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (base64-encode-region (point-min) (point-max) t)
        (concat "data:" mime ";base64," (buffer-string))))))

(defun org-substack--embed-images (html _backend info)
  "Filter: replace local image paths in HTML with embedded data.
INFO is the export communication channel."
  (if (not org-substack-embed-images)
      html
    (let ((dir (let ((in (plist-get info :input-file)))
                 (if in (file-name-directory in) default-directory)))
          (missing nil))
      (setq html
            (replace-regexp-in-string
             "<img\\([^>]*?\\)src=\"\\([^\"]+\\)\""
             (lambda (m)
               (let* ((attrs (match-string 1 m))   ; capture before other
                      (src (match-string 2 m))     ; calls clobber match data
                      (path (replace-regexp-in-string "\\`file://" "" src)))
                 (if (string-match-p "\\`\\(?:https?:\\|data:\\)" src)
                     m
                   (let ((uri (org-substack--data-uri
                               (expand-file-name (url-unhex-string path) dir))))
                     (if uri
                         (concat "<img" attrs "src=\"" uri "\"")
                       (push src missing)
                       m)))))
             html t t))
      (when missing
        (display-warning 'ox-substack
                         (format "Could not embed image(s): %s"
                                 (string-join (nreverse missing) ", "))
                         :warning))
      html)))

;;;; Back-end

(defun org-substack--template (contents info)
  "Wrap CONTENTS in a minimal standalone HTML page.
Used when exporting a full file (i.e. not body-only).  INFO is the channel."
  (org-substack--wrap-page
   contents
   (org-export-data (or (plist-get info :title) "") info)))

(org-export-define-derived-backend 'substack 'html
  :menu-entry
  '(?h 4 ((?s "As Substack HTML file" org-substack-export-to-html)))
  :options-alist
  '((:with-toc nil "toc" nil)
    (:section-numbers nil "num" nil)
    (:with-sub-superscript nil "^" '{})
    (:with-smart-quotes nil "'" t))
  :filters-alist
  '((:filter-final-output . org-substack--embed-images))
  :translate-alist
  '((footnote-reference . org-substack--footnote-reference)
    (headline . org-substack--headline)
    (inner-template . org-substack--inner-template)
    (paragraph . org-substack--paragraph)
    (section . org-substack--section)
    (template . org-substack--template)))

;;;; Clipboard

(defun org-substack--pipe (html program &rest args)
  "Send HTML to PROGRAM with ARGS on stdin.  Signal an error on failure."
  (with-temp-buffer
    (insert html)
    (let* ((coding-system-for-write 'utf-8)
           (status (apply #'call-process-region (point-min) (point-max)
                          program nil nil nil args)))
      (unless (eq status 0)
        (error "ox-substack: %s exited with status %s" program status)))))

(defun org-substack--copy-mac (html)
  "Put HTML on the macOS clipboard as rich text (public.html)."
  (let ((file (make-temp-file "ox-substack-" nil ".html")))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8))
            (with-temp-file file (insert html)))
          (unless (eq 0 (call-process
                         "osascript" nil nil nil "-l" "JavaScript" "-e"
                         (concat "ObjC.import('AppKit');"
                                 "function run(argv) {"
                                 " var s = $.NSString.stringWithContentsOfFileEncodingError("
                                 "argv[0], $.NSUTF8StringEncoding, null);"
                                 " var pb = $.NSPasteboard.generalPasteboard;"
                                 " pb.clearContents;"
                                 " pb.setStringForType(s, $.NSPasteboardTypeHTML); }")
                         file))
            (error "ox-substack: osascript failed to set the clipboard")))
      (delete-file file))))

(defun org-substack--wrap-page (body &optional title)
  "Wrap BODY in a minimal standalone HTML page with TITLE."
  (concat "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n"
          "<title>" (or (org-substack--nonempty title) "Substack export") "</title>\n"
          "<style>body{max-width:40em;margin:2em auto;font-family:Georgia,serif;line-height:1.55}"
          "hr{margin:2em 0}</style>\n"
          "</head>\n<body>\n" body "\n</body>\n</html>\n"))

(defun org-substack--copy-html (html)
  "Put HTML on the system clipboard as text/html.
Return non-nil on success, nil if no clipboard tool was found."
  (cond
   ((eq system-type 'darwin)
    (org-substack--copy-mac html) t)
   ((and (getenv "WAYLAND_DISPLAY") (executable-find "wl-copy"))
    (org-substack--pipe (concat "<meta charset=\"utf-8\">" html)
                        "wl-copy" "--type" "text/html")
    t)
   ((executable-find "xclip")
    (org-substack--pipe (concat "<meta charset=\"utf-8\">" html)
                        "xclip" "-selection" "clipboard" "-t" "text/html")
    t)
   (t nil)))

;;;; Commands

;;;###autoload
(defun org-substack-export-to-html (&optional async subtreep visible-only body-only ext-plist)
  "Export the current buffer to a Substack-ready HTML file.
The file is named after the Org file with `org-substack-extension'
\(FILE.substack.html by default).  Return the output file name.

If ASYNC is non-nil, export in a separate process.  SUBTREEP,
VISIBLE-ONLY, BODY-ONLY and EXT-PLIST are as in `org-export-as'."
  (interactive)
  (let ((file (org-export-output-file-name org-substack-extension subtreep))
        (org-export-coding-system 'utf-8))
    (org-export-to-file 'substack file
      async subtreep visible-only body-only ext-plist
      (lambda (file)
        (when org-substack-copy-to-clipboard
          (org-substack--copy-file file))
        file))))

(defun org-substack--copy-file (file)
  "Copy the body of exported FILE to the clipboard as rich text."
  (let* ((html (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8))
                   (insert-file-contents file))
                 (buffer-string)))
         (start (and (string-match "<body>\n?" html) (match-end 0)))
         (end (and start (string-match "</body>" html start)))
         (body (if (and start end) (substring html start end) html)))
    (if (org-substack--copy-html body)
        (message "Wrote %s and copied it to the clipboard. Paste into Substack."
                 (file-name-nondirectory file))
      (message "Wrote %s, but no clipboard tool was found (install wl-clipboard or xclip). Or open the file in a browser, select all, copy."
               (file-name-nondirectory file)))))

(provide 'ox-substack)
;;; ox-substack.el ends here
