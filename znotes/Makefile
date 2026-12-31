# znotes — build entry points. Everything goes through SwiftPM; scripts/env.sh picks full Xcode for XCTest.
#
#   make build     debug build of the `znotes` executable
#   make test      unit + end-to-end tests (E2E launches the real binary and kills it with SIGKILL)
#   make l10n      write the translation template and check the texts of the interface (docs/localization.md)
#   make app       release znotes.app in build/
#   make dmg       the app in a disk image to install from: build/znotes-<version>-<arch>.dmg (scripts/dmg.sh)
#   make dist      every file of a release in build/dist: the image, the plugins that are not in the app, checksums (scripts/dist.sh)
#   make run       build the app and open it
#   make measure   launch time and memory of the release app (median of several runs)
#   make bench-typing  typing latency in a generated 50 MB file (release app)
#                      (scripts/bench-typing.sh --lists: Enter in long numbered lists)
#   make measure-typing  typing in a 5 000-line .md with a plugin that decorates it: from a key to the drawing with the
#                  decorations of that key (release app and the Rust example)
#   make bench-actions  speed of the everyday actions of the editor next to their goals (release app)
#   make markdown  built-in Markdown plugin: fmt, clippy, tests, licenses, build (scripts/markdown.sh)
#   make bench-markdown  typing and preview latency of the Markdown split, typing in WYSIWYG (release app)
#   make csv       CSV plugin, not a part of the app: fmt, clippy, tests, licenses, build into plugins/csv/dist (scripts/csv.sh)
#   make bench-csv  the CSV plugin in a 50 MB file: the check, typing with and without the plugin (release app)
#   make install   copy znotes.app to $(APPDIR) and link the `znotes` command into $(BINDIR)
#   make sdk-test  Rust SDK: bindings check, fmt, clippy, tests, example and template build (scripts/sdk.sh)
#   make example-plugin  build the Rust example into sdk/rust/examples/uppercase/dist/uppercase/
#   make gen-abi   regenerate the Rust bindings from znotes_plugin.h (bindgen-cli version pinned in the script)
#   make leak-check  look for secrets and personal data in the repository and in new commits (TEXT=file: also in that text)
#   make quick     debug build and the tests that open no window
#   make which-tests  which tests the changes of this branch need and why (scripts/select_tests.py), runs nothing
#   make check     before a pull request: what CI runs for the changes of this branch
#   make ci        everything CI can run: Rust SDK, build, tests (E2E required), app bundle
#   make clean

SHELL := /bin/sh
ENV := . scripts/env.sh;
APPDIR ?= /Applications
BINDIR ?= /usr/local/bin

.PHONY: build queue test l10n l10n-check app dmg dist run measure bench-typing measure-typing bench-actions markdown bench-markdown csv bench-csv install uninstall sdk-test example-plugin gen-abi leak-check quick which-tests check ci clean

build:
	@$(ENV) swift build --arch $$ARCH

# One run of the tests at a time on this Mac: make test, make check and make ci of other working copies wait (scripts/run_queue.py).
queue:
	@python3 -B scripts/run_queue.py --owner $$PPID "make test"

# The build is not a prerequisite: with `make -j` it would not wait for the queue. `make build` alone needs no queue.
test: l10n-check queue
	@$(MAKE) --no-print-directory build
	@python3 -B scripts/test_command.py --quiet
	@python3 -B scripts/test_retry_tests.py --quiet
	@python3 -B scripts/test_bench_actions.py --quiet
	@python3 -B scripts/test_select_tests.py --quiet
	@python3 -B scripts/select_tests.py --check-map
	@python3 -B scripts/test_dmg_layout.py --quiet
	@python3 -B scripts/test_clean_test_temp.py --quiet
	@python3 -B scripts/test_run_queue.py --quiet
	@python3 -B scripts/test_report_hang.py --quiet
	@python3 -B scripts/test_ci.py --quiet
	@python3 -B scripts/clean_test_temp.py
	@$(ENV) swift test --arch $$ARCH

l10n:
	@python3 -B scripts/l10n.py template
	@$(MAKE) --no-print-directory l10n-check

# Every text of the interface goes through L and has Russian and English; the translation template has all of them.
l10n-check:
	@python3 -B scripts/test_l10n.py --quiet
	@python3 -B scripts/l10n.py check

app:
	@scripts/bundle.sh release

dmg: app
	@scripts/dmg.sh

dist: app
	@scripts/dist.sh

run: app
	open build/znotes.app

measure: app
	@scripts/measure.sh

bench-typing: app
	@scripts/bench-typing.sh

measure-typing: app example-plugin
	@scripts/measure-typing.py

bench-actions: app
	@scripts/bench-actions.py

markdown:
	@scripts/markdown.sh

bench-markdown: app
	@scripts/bench-markdown.sh

csv:
	@scripts/csv.sh

bench-csv: app csv
	@scripts/bench-csv.py

install: app
	rm -rf "$(APPDIR)/znotes.app"
	cp -R build/znotes.app "$(APPDIR)/znotes.app"
	mkdir -p "$(BINDIR)"
	ln -sf "$(APPDIR)/znotes.app/Contents/Resources/bin/znotes" "$(BINDIR)/znotes"
	@echo "installed $(APPDIR)/znotes.app and $(BINDIR)/znotes"

uninstall:
	rm -rf "$(APPDIR)/znotes.app"
	rm -f "$(BINDIR)/znotes"

sdk-test:
	@scripts/sdk.sh

example-plugin:
	@sdk/rust/examples/uppercase/build.sh

gen-abi:
	@scripts/gen-abi.sh

leak-check:
	@python3 ../scripts/leak_check.py $(if $(TEXT),--text "$(TEXT)")

quick:
	@scripts/quick.sh

which-tests:
	@python3 -B scripts/select_tests.py

check:
	@scripts/ci.sh --changed

ci:
	@scripts/ci.sh

clean:
	rm -rf .build build sdk/rust/target sdk/rust/examples/uppercase/dist plugins/markdown/target plugins/markdown/dist plugins/csv/target plugins/csv/dist
