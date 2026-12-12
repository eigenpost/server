package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// newHTTP is a client that trusts the CA in cafile ($CA_FILE when empty); with follow it follows
// redirects as a browser does, without it it returns them.
func newHTTP(cafile string, timeout time.Duration, follow bool) *http.Client {
	c := &http.Client{Transport: &http.Transport{TLSClientConfig: tlsConfig(cafile)}, Timeout: timeout}
	if !follow {
		c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	}
	return c
}

// readBody reads the whole body and closes it.
func readBody(resp *http.Response) ([]byte, error) {
	body, err := io.ReadAll(resp.Body)
	return body, errors.Join(err, resp.Body.Close())
}

func ok2xx(status int) bool { return status >= 200 && status < 300 }

func cmdFetch(args []string) {
	if len(args) != 1 && (len(args) != 3 || args[1] != "--cafile") {
		fail("fetch URL [--cafile FILE]")
	}
	u, cafile := args[0], ""
	if len(args) == 3 {
		cafile = args[2]
	}
	client := newHTTP(cafile, 10*time.Second, true)
	deadline := time.Now().Add(waitSeconds * time.Second)
	for {
		body, err := getBody(client, u)
		if err == nil {
			if _, err := os.Stdout.Write(body); err != nil {
				fail("%v", err)
			}
			return
		}
		if past(deadline) {
			fail("%s: %v", u, err)
		}
		time.Sleep(poll)
	}
}

// getBody is the body of a GET that answered 2xx.
func getBody(client *http.Client, u string) ([]byte, error) {
	resp, err := client.Get(u)
	if err != nil {
		return nil, err
	}
	body, err := readBody(resp)
	if err == nil && !ok2xx(resp.StatusCode) {
		err = fmt.Errorf("HTTP Error %d: %s", resp.StatusCode, http.StatusText(resp.StatusCode))
	}
	return body, err
}

func cmdWaitHTTPS(urls []string) {
	client := newHTTP("", 10*time.Second, true)
	for _, u := range urls {
		deadline := time.Now().Add(waitSeconds * time.Second)
		for {
			resp, err := client.Get(u)
			if err == nil {
				_, err = readBody(resp)
			}
			// A status from the server means the certificate was accepted, which is all this waits for.
			if err == nil {
				fmt.Printf("%s: %d\n", u, resp.StatusCode)
				break
			}
			if past(deadline) {
				fail("%s: no valid certificate after %ds: %v", u, waitSeconds, err)
			}
			time.Sleep(poll)
		}
	}
}

func cmdTitle(args []string) {
	want(args, 2)
	u, wanted := args[0], args[1]
	page, err := getBody(newHTTP("", 30*time.Second, true), u)
	if err != nil {
		fail("%s: %v", u, err)
	}
	got := "None"
	if m := regexp.MustCompile(`(?s)<title>(.*?)</title>`).FindSubmatch(page); m != nil {
		got = strings.TrimSpace(string(m[1]))
		if got == wanted {
			fmt.Printf("%s: %s\n", u, got)
			return
		}
		got = strconv.Quote(got)
	}
	fail("%s: title %s, want %s", u, got, strconv.Quote(wanted))
}

// getOnce GETs u over HTTPS without following redirects, waiting for a valid certificate.
func getOnce(u string) (status int, location string, body string) {
	client := newHTTP("", 10*time.Second, false)
	deadline := time.Now().Add(waitSeconds * time.Second)
	for {
		resp, err := client.Get(u)
		if err == nil {
			var raw []byte
			if raw, err = readBody(resp); err == nil {
				return resp.StatusCode, resp.Header.Get("Location"), string(raw)
			}
		}
		if past(deadline) {
			fail("%s: %v", u, err)
		}
		time.Sleep(poll)
	}
}

// ownAddress is the address this client reaches host from, as the server sees it.
func ownAddress(host string) string {
	conn, err := net.Dial("udp4", net.JoinHostPort(host, "443"))
	if err != nil {
		fail("%s: %v", host, err)
	}
	address := conn.LocalAddr().(*net.UDPAddr).IP.String()
	if err := conn.Close(); err != nil {
		fail("%s: %v", host, err)
	}
	return address
}

func cmdSite(args []string) {
	want(args, 2)
	u, text := args[0], args[1]
	parsed, err := url.Parse(u)
	if err != nil {
		fail("%s: %v", u, err)
	}
	host := strings.ToLower(parsed.Hostname())
	status, _, body := getOnce(u)
	if status != 200 || !strings.Contains(body, text) {
		fail("%s: %d, not the site: %s", u, status, strconv.Quote(prefix(body, 200)))
	}
	lines := strings.FieldsFunc(body, func(r rune) bool { return r == '\n' || r == '\r' })
	if !contains(lines, "Host: "+host) {
		fail("%s: the site was not sent its Host: %s", u, strconv.Quote(body))
	}
	address := ownAddress(host)
	if !contains(lines, "X-Forwarded-For: "+address) {
		fail("%s: the site was not sent the client's address %s: %s", u, address, strconv.Quote(body))
	}
	fmt.Printf("%s: forwarded, Host %s, X-Forwarded-For %s\n", u, host, address)
}

// prefix is the first n characters of s.
func prefix(s string, n int) string {
	r := []rune(s)
	return string(r[:min(n, len(r))])
}

func contains(list []string, s string) bool {
	for _, item := range list {
		if item == s {
			return true
		}
	}
	return false
}

func cmdRedirect(args []string) {
	want(args, 2)
	u, location := args[0], args[1]
	status, got, _ := getOnce(u)
	if status != 308 || got != location {
		fail("%s: %d to %s, want 308 to %s", u, status, got, location)
	}
	fmt.Printf("%s: %d to %s\n", u, status, got)
}

// propfind is a Depth 0 PROPFIND for the signed-in principal, as a phone's calendar app starts.
func propfind(host, path, user, password string) (int, string) {
	body := `<?xml version="1.0" encoding="utf-8"?>` +
		`<d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>`
	req, err := http.NewRequest("PROPFIND", "https://"+host+path, strings.NewReader(body))
	if err != nil {
		fail("PROPFIND %s: %v", path, err)
	}
	req.SetBasicAuth(user, password)
	req.Header.Set("Depth", "0")
	req.Header.Set("Content-Type", "application/xml; charset=utf-8")
	resp, err := newHTTP("", 30*time.Second, false).Do(req)
	if err != nil {
		fail("PROPFIND %s: %v", path, err)
	}
	raw, err := readBody(resp)
	if err != nil {
		fail("PROPFIND %s: %v", path, err)
	}
	return resp.StatusCode, string(raw)
}

func cmdCaldav(args []string) {
	want(args, 3)
	host, user, password := args[0], args[1], args[2]
	status, location, _ := getOnce("https://" + host + "/.well-known/caldav")
	redirected := status == 301 || status == 302 || status == 303 || status == 307 || status == 308
	if !redirected || location == "" {
		fail("/.well-known/caldav on %s: %d, expected a redirect", host, status)
	}
	base := &url.URL{Scheme: "https", Host: host, Path: "/"}
	target, err := base.Parse(location)
	if err != nil {
		fail("/.well-known/caldav on %s: %v", host, err)
	}
	path := target.EscapedPath()
	status, body := propfind(host, path, user, password)
	if status != 207 || !strings.Contains(body, "current-user-principal") {
		fail("PROPFIND %s as %s: %d %s", path, user, status, prefix(body, 200))
	}
	if status, _ = propfind(host, path, user, password+"-wrong"); status != 401 {
		fail("PROPFIND %s with a wrong password: %d, expected 401", path, status)
	}
	fmt.Println(path)
}

func cmdClosed(args []string) {
	if len(args) < 1 {
		fail("closed HOST PORT...")
	}
	host := args[0]
	for _, port := range args[1:] {
		if _, err := strconv.Atoi(port); err != nil {
			fail("port %s: %v", port, err)
		}
		if _, err := net.DialTimeout("tcp", net.JoinHostPort(host, port), 5*time.Second); err == nil {
			fail("%s:%s answers from outside", host, port)
		}
		fmt.Printf("%s:%s closed from outside\n", host, port)
	}
}

// cmdLookup succeeds when the resolver gives addr among name's IPv4 addresses: the test's wait for a
// record it set.
func cmdLookup(args []string) {
	want(args, 2)
	name, addr := args[0], args[1]
	ips, err := net.DefaultResolver.LookupIP(context.Background(), "ip4", name)
	if err != nil {
		fail("%s: %v", name, err)
	}
	for _, ip := range ips {
		if ip.String() == addr {
			return
		}
	}
	fail("%s is not among %s's addresses %v", addr, name, ips)
}

// cmdServeSite is a web site that was on the server before the install, as an existing webmail is in
// production: a web server on the loopback interface that answers every request with a known page
// naming the Host and X-Forwarded-For it was sent.
func cmdServeSite(args []string) {
	want(args, 1)
	page := func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			http.Error(w, "Unsupported method", http.StatusNotImplemented)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		fmt.Fprintf(w, "existing site\nHost: %s\nX-Forwarded-For: %s\n", r.Host, r.Header.Get("X-Forwarded-For"))
	}
	fail("%v", http.ListenAndServe("127.0.0.1:"+args[0], http.HandlerFunc(page)))
}
