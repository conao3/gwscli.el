## Makefile

PACKAGE_NAME := gwscli
EMACS ?= emacs
ELSMITH ?= elsmith
VOW_URL := https://github.com/conao3/vow.el
VOW_REV := 82b8e2a3975fc4f51d7142fa72aeaecc3ba61c0e
SRCS := $(filter-out %-autoloads.el,$(wildcard *.el))

.PHONY: all
all: help

.PHONY: help
help:
	$(info )
	$(info Commands)
	$(info ========)
	$(info   - make               # Show this help)
	$(info   - make deps          # Install pinned vow from GitHub into .keg)
	$(info   - make build         # Compile Elisp files)
	$(info   - make lint          # Lint Elisp files)
	$(info   - make test          # Compile Elisp files and run the tests)
	$(info   - make version-check # Check uses of functions newer than the minimum Emacs)
	$(info   - make check         # Run lint, test, and version-check)
	$(info   - make demo          # Open the views with placeholder data)
	$(info   - make screenshots   # Write screenshots of the demo to docs/assets)
	$(info   - make schema        # Capture the public gwscli tool schemas again)
	$(info   - make clean         # Clean compiled files)
	$(info )

.PHONY: deps
deps:
	$(EMACS) -Q --batch --eval "(progn (setq user-emacs-directory (expand-file-name (format \".keg/%s/\" emacs-version)) package-user-dir (expand-file-name \"elpa\" user-emacs-directory)) (make-directory user-emacs-directory t) (package-initialize) (unless (package-installed-p (quote vow)) (package-vc-install \"$(VOW_URL)\" \"$(VOW_REV)\")))"

.PHONY: build
build: deps
	keg build

.PHONY: lint
lint: deps
	keg lint

.PHONY: test
test: build
	keg exec $(EMACS) --batch -L . -l test/$(PACKAGE_NAME)-tests.el -f cort-test-run

.PHONY: version-check
version-check:
	@[ -n "$(SRCS)" ] || { echo "No .el files found" >&2; exit 1; }
	@req=$$(grep -m 1 '^;; Package-Requires:' $(PACKAGE_NAME).el) || exit 1; \
	status=0; \
	for f in $(SRCS); do \
	  if grep -q '^;; Package-Requires:' "$$f"; then \
	    json=$$($(ELSMITH) check check-file --file "$$f" --output json) || exit 1; \
	  else \
	    json=$$(awk -v r="$$req" 'NR==2 && $$0=="" {print r; next} NR==1 {print; print r; next} {print}' "$$f" \
	      | $(ELSMITH) check check-file --file - --output json) || exit 1; \
	  fi; \
	  out=$$(printf '%s' "$$json" | jq -r '.Diagnostics[] | select(.Code == "emacs-version-requirement") | "\(.Line + 1):\(.Character + 1): \(.Message)"') || exit 1; \
	  if [ -n "$$out" ]; then printf '%s\n' "$$out" | sed "s|^|$$f:|"; status=1; fi; \
	done; \
	exit $$status

.PHONY: check
check: lint test version-check

.PHONY: demo
demo: build
	GWSCLI_GUI_DEMO=1 keg exec $(EMACS) -Q -L . -l test/gwscli-demo.el

.PHONY: screenshots
screenshots: build
	GWSCLI_GUI_DEMO=1 GWSCLI_DEMO_OUTPUT=docs/assets keg exec $(EMACS) -Q -L . -l test/gwscli-demo.el

.PHONY: schema
schema:
	test/fetch-schema

.PHONY: clean
clean:
	keg clean
