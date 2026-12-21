package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
	"golang.org/x/crypto/acme"
)

type challengeRecords struct {
	sync.RWMutex
	txt map[string]string
}

func (r *challengeRecords) ServeDNS(w dns.ResponseWriter, query *dns.Msg) {
	response := new(dns.Msg).SetReply(query)
	response.Authoritative = true
	r.RLock()
	defer r.RUnlock()
	for _, question := range query.Question {
		value, ok := r.txt[question.Name]
		if ok && question.Qtype == dns.TypeTXT {
			response.Answer = append(response.Answer, &dns.TXT{
				Hdr: dns.RR_Header{Name: question.Name, Rrtype: dns.TypeTXT, Class: dns.ClassINET, Ttl: 1},
				Txt: []string{value},
			})
		}
	}
	if err := w.WriteMsg(response); err != nil {
		log.Printf("write DNS response: %v", err)
	}
}

func order(ctx context.Context, client *acme.Client, records *challengeRecords, dir, name, stem string) ([][]byte, string, error) {
	csrPEM, err := os.ReadFile(filepath.Join(dir, stem+".csr"))
	if err != nil {
		return nil, "", err
	}
	csr, _ := pem.Decode(csrPEM)
	if csr == nil || csr.Type != "CERTIFICATE REQUEST" {
		return nil, "", errors.New("expected a PEM certificate request")
	}
	order, err := client.AuthorizeOrder(ctx, acme.DomainIDs(name))
	if err != nil {
		return nil, "", err
	}
	for _, url := range order.AuthzURLs {
		authz, err := client.GetAuthorization(ctx, url)
		if err != nil {
			return nil, "", err
		}
		if authz.Status == acme.StatusValid {
			continue
		}
		index := slices.IndexFunc(authz.Challenges, func(c *acme.Challenge) bool { return c.Type == "dns-01" })
		if index < 0 {
			return nil, "", errors.New("server did not offer dns-01")
		}
		challenge := authz.Challenges[index]
		value, err := client.DNS01ChallengeRecord(challenge.Token)
		if err != nil {
			return nil, "", err
		}
		fqdn := dns.Fqdn("_acme-challenge." + name)
		records.Lock()
		records.txt[fqdn] = value
		records.Unlock()
		if _, err = client.Accept(ctx, challenge); err != nil {
			return nil, "", err
		}
		if _, err = client.WaitAuthorization(ctx, url); err != nil {
			return nil, "", err
		}
		records.Lock()
		delete(records.txt, fqdn)
		records.Unlock()
		fmt.Printf("PASS ACME dns-01 authorization %s\n", name)
	}
	ready, err := client.WaitOrder(ctx, order.URI)
	if err != nil {
		return nil, "", err
	}
	return client.CreateOrderCert(ctx, ready.FinalizeURL, csr.Bytes, true)
}

func requireProblem(err error, problem string) error {
	var detail *acme.Error
	if !errors.As(err, &detail) || detail.ProblemType != "urn:ietf:params:acme:error:"+problem {
		return fmt.Errorf("expected ACME problem %s, got %v", problem, err)
	}
	fmt.Printf("PASS ACME problem %s (HTTP %d)\n", problem, detail.StatusCode)
	return nil
}

func run(directory, dnsAddress, dir string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	roots := x509.NewCertPool()
	rootPEM, err := os.ReadFile(filepath.Join(dir, "root.pem"))
	if err != nil {
		return err
	}
	if !roots.AppendCertsFromPEM(rootPEM) {
		return errors.New("cannot load lab root CA")
	}
	transport := &http.Transport{TLSClientConfig: &tls.Config{
		RootCAs: roots, MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{tls.MLKEM1024},
	}}
	defer transport.CloseIdleConnections()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	client := &acme.Client{Key: key, DirectoryURL: directory, HTTPClient: &http.Client{Transport: transport}}
	_, err = client.Register(ctx, &acme.Account{}, acme.AcceptTOS)
	if err := requireProblem(err, "externalAccountRequired"); err != nil {
		return fmt.Errorf("registration without EAB: %w", err)
	}
	eabJSON, err := os.ReadFile(filepath.Join(dir, "eab.json"))
	if err != nil {
		return err
	}
	var eab struct{ ID, Key string }
	if err := json.Unmarshal(eabJSON, &eab); err != nil {
		return err
	}
	hmacKey, err := base64.RawURLEncoding.DecodeString(eab.Key)
	if err != nil {
		return err
	}
	account := &acme.Account{ExternalAccountBinding: &acme.ExternalAccountBinding{KID: eab.ID, Key: hmacKey}}
	if _, err := client.Register(ctx, account, acme.AcceptTOS); err != nil {
		return fmt.Errorf("register with EAB: %w", err)
	}
	fmt.Println("PASS ACME EAB registration (ES256 account, HS256 EAB, TLS 1.3 MLKEM1024)")

	packet, err := net.ListenPacket("udp", dnsAddress)
	if err != nil {
		return err
	}
	defer packet.Close()
	records := &challengeRecords{txt: make(map[string]string)}
	server := &dns.Server{PacketConn: packet, Handler: records}
	go func() {
		if err := server.ActivateAndServe(); err != nil && !errors.Is(err, net.ErrClosed) {
			log.Printf("DNS server: %v", err)
		}
	}()

	var first []byte
	for _, stem := range []string{"acme", "acme-renewed"} {
		chain, certURL, err := order(ctx, client, records, dir, "acme.pqc.test", stem)
		if err != nil {
			return fmt.Errorf("order %s: %w", stem, err)
		}
		if len(chain) < 2 {
			return fmt.Errorf("order %s returned %d certificates", stem, len(chain))
		}
		fetched, err := client.FetchCert(ctx, certURL, true)
		if err != nil || !slices.EqualFunc(chain, fetched, func(a, b []byte) bool { return slices.Equal(a, b) }) {
			return fmt.Errorf("order %s certificate download differs: %v", stem, err)
		}
		var bundle []byte
		for _, cert := range chain {
			bundle = append(bundle, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert})...)
		}
		if err := os.WriteFile(filepath.Join(dir, stem+"-chain.pem"), bundle, 0600); err != nil {
			return err
		}
		if first == nil {
			first = chain[0]
		} else if slices.Equal(first, chain[0]) {
			return errors.New("ACME reissuance returned the original leaf")
		}
		fmt.Printf("PASS ACME order and certificate download %s (%d certificates)\n", stem, len(chain))
	}
	_, _, err = order(ctx, client, records, dir, "rsa.pqc.test", "acme-rsa")
	if problemErr := requireProblem(err, "badCSR"); problemErr != nil {
		return problemErr
	}
	if !strings.Contains(err.Error(), "role requires keys of type mldsa") {
		return fmt.Errorf("unexpected RSA CSR rejection: %w", err)
	}
	if err := client.RevokeCert(ctx, nil, first, acme.CRLReasonUnspecified); err != nil {
		return fmt.Errorf("ACME revoke with account key: %w", err)
	}
	fmt.Println("PASS ACME revocation authorized by the issuing account")
	return nil
}

func main() {
	if len(os.Args) != 4 {
		log.Fatal("usage: pqc-acme DIRECTORY DNS_ADDRESS ARTIFACT_DIR")
	}
	if err := run(os.Args[1], os.Args[2], os.Args[3]); err != nil {
		log.Fatal(err)
	}
}
