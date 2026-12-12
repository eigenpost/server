# The webmail image the simulation runs; built from a checkout of eigenpost/webmail.
WEBMAIL_IMAGE ?= eigenpost-webmail:dev
WEBMAIL_SRC ?= ../webmail
# Eigenpost's mox, with Sieve, built from a checkout of the fork until its image is published.
MOX_IMAGE ?= eigenpost-mox:sieve
MOX_SRC ?= ../mox
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.10.0

.PHONY: test test-pinned lint webmail-image mox-image

# The install, end to end, on the simulated internet in test/.
test:
	WEBMAIL_IMAGE=$(WEBMAIL_IMAGE) MOX_IMAGE=$(MOX_IMAGE) test/run.sh

# The same with the images images/Dockerfile pins, as published: what operators get, and what CI runs.
test-pinned:
	PINNED=1 test/run.sh

lint:
	docker run --rm -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -s sh install.sh test/run.sh test/rollback.sh test/stalwart.sh

webmail-image:
	docker build -f $(WEBMAIL_SRC)/docker/backend.Dockerfile -t $(WEBMAIL_IMAGE) $(WEBMAIL_SRC)

mox-image:
	docker build -t $(MOX_IMAGE) $(MOX_SRC)
