# The webmail image the simulation runs; built from a checkout of imapio/webmail.
WEBMAIL_IMAGE ?= imapio-webmail:dev
WEBMAIL_SRC ?= ../imapio
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.10.0

.PHONY: test lint webmail-image

# The install, end to end, on the simulated internet in test/.
test:
	WEBMAIL_IMAGE=$(WEBMAIL_IMAGE) test/run.sh

lint:
	docker run --rm -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -s sh install.sh test/run.sh

webmail-image:
	docker build -f $(WEBMAIL_SRC)/docker/backend.Dockerfile -t $(WEBMAIL_IMAGE) $(WEBMAIL_SRC)
