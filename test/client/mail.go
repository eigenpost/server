package main

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/smtp"
	"net/textproto"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapclient"
)

// shortcut: the message is 7-bit ASCII as written; a non-ASCII subject would need MIME encoding.
const messageFormat = "From: %s\r\nTo: %s\r\nSubject: %s\r\nContent-Type: text/plain; charset=\"utf-8\"\r\n" +
	"Content-Transfer-Encoding: 7bit\r\nMIME-Version: 1.0\r\n\r\n%s\r\n"

// send sends over submission (465), retrying until the server takes it.
func send(host, user, password, to, subject string) {
	deadline := time.Now().Add(waitSeconds * time.Second)
	for {
		err := sendOnce(host, user, password, to, fmt.Sprintf(messageFormat, user, to, subject, subject))
		if err == nil {
			break
		}
		if past(deadline) {
			fail("send from %s via %s: %v", user, host, err)
		}
		time.Sleep(poll)
	}
	fmt.Printf("sent %s from %s to %s\n", strconv.Quote(subject), user, to)
}

func sendOnce(host, user, password, to, message string) error {
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 30 * time.Second}, "tcp", net.JoinHostPort(host, "465"), tlsConfig(""))
	if err != nil {
		return err
	}
	if err := conn.SetDeadline(time.Now().Add(30 * time.Second)); err != nil {
		return errors.Join(err, conn.Close())
	}
	c, err := smtp.NewClient(conn, host)
	if err != nil {
		return errors.Join(err, conn.Close())
	}
	err = c.Auth(smtp.PlainAuth("", user, password, host))
	if err == nil {
		err = c.Mail(user)
	}
	if err == nil {
		err = c.Rcpt(to)
	}
	if err == nil {
		var w io.WriteCloser
		if w, err = c.Data(); err == nil {
			_, err = io.WriteString(w, message)
			err = errors.Join(err, w.Close())
		}
	}
	if err == nil {
		return c.Quit()
	}
	return errors.Join(err, c.Close())
}

func cmdSend(args []string) {
	want(args, 5)
	send(args[0], args[1], args[2], args[3], args[4])
}

// withIMAP signs in to host's IMAP (993) and runs f.
func withIMAP(host, user, password string, f func(*imapclient.Client) error) error {
	c, err := imapclient.DialTLS(net.JoinHostPort(host, "993"), &imapclient.Options{TLSConfig: tlsConfig("")})
	if err != nil {
		return err
	}
	err = c.Login(user, password).Wait()
	if err == nil {
		err = f(c)
	}
	if err == nil {
		err = c.Logout().Wait()
	}
	return errors.Join(err, c.Close())
}

// header parses a message's header as IMAP sends it.
func header(raw []byte) (textproto.MIMEHeader, error) {
	h, err := textproto.NewReader(bufio.NewReader(bytes.NewReader(raw))).ReadMIMEHeader()
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	return h, nil
}

// subjects are the subjects of the messages in a folder, none when it doesn't exist.
func subjects(host, user, password, folder string) []string {
	var out []string
	section := &imap.FetchItemBodySection{Specifier: imap.PartSpecifierHeader, HeaderFields: []string{"Subject"}, Peek: true}
	err := withIMAP(host, user, password, func(c *imapclient.Client) error {
		selected, err := c.Select(folder, &imap.SelectOptions{ReadOnly: true}).Wait()
		var refused *imap.Error
		if errors.As(err, &refused) && refused.Type == imap.StatusResponseTypeNo {
			return nil
		}
		if err != nil || selected.NumMessages == 0 {
			return err
		}
		var all imap.SeqSet
		all.AddRange(1, 0)
		messages, err := c.Fetch(all, &imap.FetchOptions{BodySection: []*imap.FetchItemBodySection{section}}).Collect()
		if err != nil {
			return err
		}
		for _, m := range messages {
			h, err := header(m.FindBodySection(section))
			if err != nil {
				return err
			}
			out = append(out, strings.TrimSpace(h.Get("Subject")))
		}
		return nil
	})
	if err != nil {
		fail("IMAP %s@%s: %v", user, host, err)
	}
	return out
}

func countOf(list []string, s string) int {
	n := 0
	for _, item := range list {
		if item == s {
			n++
		}
	}
	return n
}

func cmdCount(args []string) {
	want(args, 6)
	host, user, password, subject := args[0], args[1], args[2], args[3]
	wanted, err := strconv.Atoi(args[4])
	if err != nil {
		fail("N: %v", err)
	}
	seconds, err := strconv.Atoi(args[5])
	if err != nil {
		fail("SECONDS: %v", err)
	}
	deadline := time.Now().Add(waitSeconds * time.Second)
	for countOf(subjects(host, user, password, "INBOX"), subject) < wanted {
		if past(deadline) {
			fail("fewer than %d %s for %s within %ds", wanted, strconv.Quote(subject), user, waitSeconds)
		}
		time.Sleep(poll)
	}
	time.Sleep(time.Duration(seconds) * time.Second)
	if got := countOf(subjects(host, user, password, "INBOX"), subject); got != wanted {
		fail("%d %s for %s, want %d", got, strconv.Quote(subject), user, wanted)
	}
	fmt.Printf("%s has %d %s, still after %ds\n", user, wanted, strconv.Quote(subject), seconds)
}

// lastHeader is the header of the inbox's last message whose subject holds subject, nil when none does.
func lastHeader(host, user, password, subject string) (textproto.MIMEHeader, error) {
	var h textproto.MIMEHeader
	section := &imap.FetchItemBodySection{Specifier: imap.PartSpecifierHeader, Peek: true}
	err := withIMAP(host, user, password, func(c *imapclient.Client) error {
		if _, err := c.Select("INBOX", &imap.SelectOptions{ReadOnly: true}).Wait(); err != nil {
			return err
		}
		found, err := c.Search(&imap.SearchCriteria{Header: []imap.SearchCriteriaHeaderField{{Key: "Subject", Value: subject}}}, nil).Wait()
		if err != nil {
			return err
		}
		ids := found.AllSeqNums()
		if len(ids) == 0 {
			return nil
		}
		messages, err := c.Fetch(imap.SeqSetNum(ids[len(ids)-1]), &imap.FetchOptions{BodySection: []*imap.FetchItemBodySection{section}}).Collect()
		if err != nil || len(messages) == 0 {
			return err
		}
		h, err = header(messages[0].FindBodySection(section))
		return err
	})
	return h, err
}

func cmdExpect(args []string) {
	if len(args) != 4 && len(args) != 5 {
		fail("expect HOST USER PASSWORD SUBJECT [FROM_DOMAIN]")
	}
	host, user, password, subject := args[0], args[1], args[2], args[3]
	deadline := time.Now().Add(waitSeconds * time.Second)
	var h textproto.MIMEHeader
	for {
		var err error
		h, err = lastHeader(host, user, password, subject)
		if h != nil {
			break
		}
		if err != nil && past(deadline) {
			fail("IMAP %s@%s: %v", user, host, err)
		}
		if past(deadline) {
			fail("%s did not reach %s within %ds", strconv.Quote(subject), user, waitSeconds)
		}
		time.Sleep(poll)
	}
	fmt.Printf("%s has %s\n", user, strconv.Quote(subject))
	if len(args) < 5 || args[4] == "" {
		return
	}
	fromDomain := args[4]
	results := regexp.MustCompile(`\s+`).ReplaceAllString(strings.Join(h.Values("Authentication-Results"), " "), " ")
	fmt.Printf("Authentication-Results: %s\n", results)
	for _, check := range []string{"dkim", "spf", "dmarc"} {
		if !regexp.MustCompile(`\b` + check + `=pass\b`).MatchString(results) {
			fail("%s did not pass for mail from %s", check, fromDomain)
		}
	}
	if !strings.Contains(results, "header.d="+fromDomain) && !strings.Contains(results, "header.from="+fromDomain) {
		fail("the results are not for %s", fromDomain)
	}
	fmt.Println("dkim, spf and dmarc pass")
}

// sieveResponse reads lines up to the one that ends a ManageSieve response, or the connection's end.
func sieveResponse(r *textproto.Reader, host string) []string {
	var lines []string
	for {
		line, err := r.ReadLine()
		if err != nil && !errors.Is(err, io.EOF) {
			fail("%s:4190: %v", host, err)
		}
		line = strings.TrimSpace(line)
		lines = append(lines, line)
		if line == "" || strings.HasPrefix(line, "OK") || strings.HasPrefix(line, "NO") || strings.HasPrefix(line, "BYE") {
			return lines
		}
	}
}

// The process ends right after this command, which closes its connection.
func cmdSieveStartTLS(args []string) {
	want(args, 1)
	host := args[0]
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(host, "4190"), 30*time.Second)
	if err != nil {
		fail("%s:4190: %v", host, err)
	}
	if err := conn.SetDeadline(time.Now().Add(30 * time.Second)); err != nil {
		fail("%s:4190: %v", host, err)
	}
	r := textproto.NewReader(bufio.NewReader(conn))
	greeting := sieveResponse(r, host)
	if !strings.HasPrefix(greeting[len(greeting)-1], "OK") || !contains(greeting, `"STARTTLS"`) {
		fail("%s:4190 greeting: %q", host, greeting)
	}
	if _, err := io.WriteString(conn, "STARTTLS\r\n"); err != nil {
		fail("%s:4190: %v", host, err)
	}
	if answer := sieveResponse(r, host); !strings.HasPrefix(answer[0], "OK") {
		fail("%s:4190 STARTTLS: %s", host, answer[0])
	}
	config := tlsConfig("")
	config.ServerName = host
	secure := tls.Client(conn, config)
	if err := secure.Handshake(); err != nil {
		fail("%s:4190 STARTTLS: %v", host, err)
	}
	capabilities := sieveResponse(textproto.NewReader(bufio.NewReader(secure)), host)
	sasl := false
	for _, c := range capabilities {
		sasl = sasl || (strings.HasPrefix(c, `"SASL"`) && strings.Contains(c, "PLAIN"))
	}
	if !sasl {
		fail("%s:4190 after STARTTLS: %q", host, capabilities)
	}
	fmt.Printf("%s:4190 answers ManageSieve; STARTTLS with a valid certificate, then SASL offered\n", host)
}
