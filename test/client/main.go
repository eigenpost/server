// The simulated internet's mail client and browser: the webmail's API, submission and IMAP.
//
// Every connection verifies TLS against the test CA in $CA_FILE, as a real client would against the
// public ones. $WEBMAIL_BASE, such as http://127.0.0.1:8090, sends the API calls there instead of to
// https://$WEBMAIL_HOST, for a webmail that has no HTTPS of its own. The same binary runs the web site
// that was on the server before the install (serve-site), so the test needs one image for both.
package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"os"
	"time"
)

const usage = `
    client fetch URL [--cafile FILE]                 print a page once it answers
    client wait-https URL...                         wait until each URL answers with a valid certificate
    client login EMAIL PASSWORD                      print an access token
    client login-refused EMAIL PASSWORD              require 403 administrator_required
    client title URL TITLE                           require the page's <title> to be TITLE
    client site URL TEXT                             require the page to hold TEXT and to have been sent
                                                     the URL's host and this client's address in
                                                     X-Forwarded-For
    client redirect URL LOCATION                     require a permanent redirect to LOCATION
    client add-mailbox TOKEN ADDRESS PASSWORD        add a mailbox through the admin API
    client login-cookie EMAIL PASSWORD               sign in and print the session cookie's value
    client renew COOKIE                              require the session to still be signed in, as a
                                                     browser's is, and print a new access token
    client account-opens TOKEN ADDRESS               require the person's mailbox ADDRESS to list its
                                                     folders with its stored password, which stays ok
    client webmail-send TOKEN FROM TO SUBJECT        send through the webmail as the person's mailbox FROM
                                                     and require the copy in Sent
    client mailboxes TOKEN DOMAIN                    print the domain's mailboxes
    client setup-refused                             require setup to be open and refuse without the code
    client setup CODE ADDRESS PASSWORD               give the code, choose the bundled server and create
                                                     the first administrator; print an access token
    client setup-step STEP                           require setup to be at STEP
    client put-setting TOKEN KEY JSON                set an admin app setting
    client finish-setup TOKEN                        end setup
    client setup-closed CODE                         require setup to be over and the code to answer 404
    client send HOST USER PASSWORD TO SUBJECT        send over submission (465)
    client closed HOST PORT...                       fail if any port answers from outside
    client caldav HOST USER PASSWORD                 require /.well-known/caldav to lead to calendars that
                                                     answer the account's password and refuse a wrong one
    client sieve-starttls HOST                       require ManageSieve on 4190 with a valid certificate
                                                     after STARTTLS
    client set-filters TOKEN JSON                    save filter rules through the webmail and make them
                                                     the active script
    client set-auto-reply TOKEN JSON                 save the auto-reply through the webmail
    client filters-available TOKEN                   require the filters to be offered
    client filter-delivery TOKEN USER PASSWORD FOLDER SENDER_HOST SENDER SENDER_PASSWORD FILTERED PLAIN
                                                     watch USER's inbox through the webmail's live events,
                                                     send FILTERED and require it in FOLDER only, with no new
                                                     mail event for the inbox; then send PLAIN and require
                                                     it in the inbox with one
    client count HOST USER PASSWORD SUBJECT N SECONDS
                                                     require exactly N messages with SUBJECT in the inbox,
                                                     still N after SECONDS
    client expect HOST USER PASSWORD SUBJECT [FROM_DOMAIN]
                                                     wait for the message over IMAP (993); with
                                                     FROM_DOMAIN, require DKIM, SPF and DMARC to pass
    client lookup NAME ADDR                          succeed when ADDR is among NAME's IPv4 addresses
    client serve-site PORT                           serve the page of the site that was on the server
                                                     before, on the loopback interface
`

const waitSeconds = 240

// How often a wait looks again. Each look is one connection or request, cheap next to the delivery or
// start it waits for, so a short interval only ends the wait sooner.
const poll = time.Second

var commands = map[string]func([]string){
	"fetch":             cmdFetch,
	"wait-https":        cmdWaitHTTPS,
	"login":             cmdLogin,
	"login-refused":     cmdLoginRefused,
	"title":             cmdTitle,
	"site":              cmdSite,
	"redirect":          cmdRedirect,
	"add-mailbox":       cmdAddMailbox,
	"mailboxes":         cmdMailboxes,
	"login-cookie":      cmdLoginCookie,
	"renew":             cmdRenew,
	"account-opens":     cmdAccountOpens,
	"webmail-send":      cmdWebmailSend,
	"setup-refused":     cmdSetupRefused,
	"setup":             cmdSetup,
	"setup-step":        cmdSetupStep,
	"put-setting":       cmdPutSetting,
	"finish-setup":      cmdFinishSetup,
	"setup-closed":      cmdSetupClosed,
	"send":              cmdSend,
	"expect":            cmdExpect,
	"closed":            cmdClosed,
	"caldav":            cmdCaldav,
	"sieve-starttls":    cmdSieveStartTLS,
	"set-filters":       cmdSetFilters,
	"set-auto-reply":    cmdSetAutoReply,
	"filters-available": cmdFiltersAvailable,
	"filter-delivery":   cmdFilterDelivery,
	"count":             cmdCount,
	"lookup":            cmdLookup,
	"serve-site":        cmdServeSite,
}

func main() {
	if len(os.Args) < 2 || commands[os.Args[1]] == nil {
		fail(usage)
	}
	commands[os.Args[1]](os.Args[2:])
}

func fail(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "FAIL: "+format+"\n", a...)
	os.Exit(1)
}

// want ends the command unless it was given exactly n arguments.
func want(args []string, n int) {
	if len(args) != n {
		fail("%s takes %d arguments, got %d%s", os.Args[1], n, len(args), usage)
	}
}

func env(name string) string {
	v := os.Getenv(name)
	if v == "" {
		fail("$%s is not set", name)
	}
	return v
}

// tlsConfig trusts only the CA in cafile, $CA_FILE when empty, as the test's clients do.
func tlsConfig(cafile string) *tls.Config {
	if cafile == "" {
		cafile = env("CA_FILE")
	}
	pem, err := os.ReadFile(cafile)
	if err != nil {
		fail("%v", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		fail("no certificate in %s", cafile)
	}
	return &tls.Config{RootCAs: pool}
}

func past(deadline time.Time) bool { return time.Now().After(deadline) }

// jsonText is a JSON value as the server sent it, for messages; null when it sent nothing.
func jsonText(raw []byte) string {
	if t := bytes.TrimSpace(raw); len(t) > 0 {
		return string(t)
	}
	return "null"
}
