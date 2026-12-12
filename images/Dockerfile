# The images install.sh runs, one FROM line per image, named by its AS. Nothing builds this file:
# install.sh and test/run.sh read the FROM lines, and it is a Dockerfile so that Dependabot finds the
# pins and opens a pull request when a newer image is published, which the end-to-end test then runs.
#
# mox is Eigenpost's build of v0.0.15, with Sieve, ManageSieve, calendars and the identity service; a
# mox that offers ManageSieve gets it enabled, and the webmail's filters and auto-reply with it, and one
# that offers the identity service signs the webmail's people in with tokens. The two go together: 0.12
# of the webmail is made for this mox.
FROM ghcr.io/eigenpost/mox:v0.0.15-eigenpost.3 AS mox
# 0.7.0 was the first under the name Eigenpost, the first to read EIGENPOST_ names.
FROM ghcr.io/eigenpost/webmail:0.12.1 AS webmail
# Only minor versions move: a new major version of Postgres can't open the data of the old one.
FROM postgres:16.6-alpine AS postgres
