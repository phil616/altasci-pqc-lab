package main

import (
	"bytes"
	"crypto"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

type transitSigner struct {
	client *http.Client
	url    string
	token  string
	public *mldsa.PublicKey
}

func (signer transitSigner) Public() crypto.PublicKey {
	return signer.public
}

func (signer transitSigner) Sign(_ io.Reader, message []byte, opts crypto.SignerOpts) ([]byte, error) {
	if opts.HashFunc() != 0 {
		return nil, errors.New("ML-DSA-87 must receive the original certificate data")
	}
	payload := struct {
		Input      string `json:"input"`
		KeyVersion int    `json:"key_version"`
		Prehashed  bool   `json:"prehashed"`
	}{Input: base64.StdEncoding.EncodeToString(message), KeyVersion: 1}
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	request, err := http.NewRequest(http.MethodPost, signer.url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	request.Header.Set("X-Vault-Token", signer.token)
	request.Header.Set("Content-Type", "application/json")
	response, err := signer.client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("OpenBao Transit signing failed: %s", response.Status)
	}
	var result struct {
		Data struct {
			Signature string
		}
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, 128<<10)).Decode(&result); err != nil {
		return nil, err
	}
	signature, ok := strings.CutPrefix(result.Data.Signature, "vault:v1:")
	if !ok {
		return nil, errors.New("unexpected Transit signature version")
	}
	return base64.StdEncoding.DecodeString(signature)
}

func readPublicKey(path, keyName string) (*mldsa.PublicKey, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var record struct {
		Data struct {
			Name            string
			Type            string
			LatestVersion   int `json:"latest_version"`
			Exportable      *bool
			PlaintextBackup *bool `json:"allow_plaintext_backup"`
			Derived         *bool
			Keys            map[string]struct {
				PublicKey []byte `json:"public_key"`
			}
		}
	}
	if err := json.Unmarshal(data, &record); err != nil {
		return nil, err
	}
	key := record.Data
	if key.Name != keyName || key.Type != "mldsa-87" || key.LatestVersion != 1 ||
		key.Exportable == nil || *key.Exportable || key.PlaintextBackup == nil || *key.PlaintextBackup ||
		key.Derived == nil || *key.Derived {
		return nil, fmt.Errorf("expected non-exportable, non-derived ML-DSA-87 key %q, version 1", keyName)
	}
	return mldsa.NewPublicKey(mldsa.MLDSA87(), key.Keys["1"].PublicKey)
}

func caTemplate(public *mldsa.PublicKey, commonName string, notBefore, notAfter time.Time) (*x509.Certificate, error) {
	serial, err := rand.Int(rand.Reader, new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), 159), big.NewInt(1)))
	if err != nil {
		return nil, err
	}
	serial.Add(serial, big.NewInt(1))
	// RFC 7093 method 2 uses the leftmost 160 bits of SHA-384.
	ski := sha512.Sum384(public.Bytes())
	return &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   commonName,
			Organization: []string{"AltasCI Inc"},
		},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		SignatureAlgorithm:    x509.MLDSA87,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLen:            -1,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		SubjectKeyId:          ski[:20],
	}, nil
}

func readPEM(path, blockType string) ([]byte, error) {
	contents, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	block, rest := pem.Decode(contents)
	if block == nil || block.Type != blockType || len(bytes.TrimSpace(rest)) != 0 {
		return nil, fmt.Errorf("%s must contain exactly one %s PEM block", path, blockType)
	}
	return block.Bytes, nil
}

func intermediateTemplate(signer transitSigner, issuerPath, csrPath, commonName, baseAddress string,
	notBefore time.Time, years int) (*x509.Certificate, *x509.Certificate, *mldsa.PublicKey, error) {
	issuerDER, err := readPEM(issuerPath, "CERTIFICATE")
	if err != nil {
		return nil, nil, nil, err
	}
	issuer, err := x509.ParseCertificate(issuerDER)
	if err != nil {
		return nil, nil, nil, err
	}
	expectedSKI := sha512.Sum384(signer.public.Bytes())
	if !signer.public.Equal(issuer.PublicKey) || !bytes.Equal(issuer.SubjectKeyId, expectedSKI[:20]) ||
		issuer.SignatureAlgorithm != x509.MLDSA87 || !bytes.Equal(issuer.RawSubject, issuer.RawIssuer) || issuer.MaxPathLen != -1 ||
		issuer.KeyUsage&x509.KeyUsageCertSign == 0 || issuer.CheckSignatureFrom(issuer) != nil {
		return nil, nil, nil, errors.New("issuer must be the verified ML-DSA-87 root for this Transit key")
	}
	if notBefore.Before(issuer.NotBefore) {
		notBefore = issuer.NotBefore
	}
	notAfter := notBefore.AddDate(years, 0, 0)
	if !notAfter.Before(issuer.NotAfter) || notBefore.After(time.Now().UTC()) {
		return nil, nil, nil, errors.New("intermediate validity must begin by now and end before the root expires")
	}
	csrDER, err := readPEM(csrPath, "CERTIFICATE REQUEST")
	if err != nil {
		return nil, nil, nil, err
	}
	csr, err := x509.ParseCertificateRequest(csrDER)
	if err != nil {
		return nil, nil, nil, err
	}
	public, ok := csr.PublicKey.(*mldsa.PublicKey)
	if !ok || public.Parameters() != mldsa.MLDSA87() || csr.SignatureAlgorithm != x509.MLDSA87 ||
		public.Equal(signer.public) || csr.Subject.CommonName != commonName || len(csr.Subject.Organization) != 1 ||
		csr.Subject.Organization[0] != "AltasCI Inc" {
		return nil, nil, nil, errors.New("CSR must carry the approved AltasCI Inc subject and a distinct ML-DSA-87 key")
	}
	if err := csr.CheckSignature(); err != nil {
		return nil, nil, nil, fmt.Errorf("verify CSR signature: %w", err)
	}
	base, err := url.Parse(baseAddress)
	if err != nil || (base.Scheme != "http" && base.Scheme != "https") || base.Hostname() == "" || base.User != nil ||
		base.RawQuery != "" || base.Fragment != "" || base.ForceQuery {
		return nil, nil, nil, errors.New("set -publication-base to the HTTP(S) directory serving the root certificate and CRL")
	}
	template, err := caTemplate(public, commonName, notBefore, notAfter)
	if err != nil {
		return nil, nil, nil, err
	}
	template.MaxPathLen = 0
	template.MaxPathLenZero = true
	template.AuthorityKeyId = issuer.SubjectKeyId
	template.IssuingCertificateURL = []string{base.JoinPath("root-v3.der").String()}
	template.CRLDistributionPoints = []string{base.JoinPath("root-v3.crl").String()}
	return template, issuer, public, nil
}

func simplePathSegment(value string) bool {
	return value != "" && value != "." && value != ".." && !strings.ContainsAny(value, "/\\?#% \t\r\n")
}

func main() {
	address := flag.String("addr", "", "OpenBao management HTTPS origin")
	caFile := flag.String("ca-file", "", "trusted management HTTPS certificate or CA bundle")
	keyRecord := flag.String("key-record", "", "verified public Transit key metadata JSON")
	transitMount := flag.String("transit-mount", "altasci-pqc-root-signing-v3", "dedicated Transit mount name")
	transitKey := flag.String("transit-key", "root-v3-key", "expected Transit key name")
	commonName := flag.String("common-name", "AltasCI-PQC Root CA v3", "certificate common name")
	years := flag.Int("years", 0, "required positive number of calendar years of validity")
	issuerFile := flag.String("issuer-cert", "", "existing root certificate PEM for intermediate signing")
	csrFile := flag.String("csr", "", "approved intermediate CSR PEM")
	publicationBase := flag.String("publication-base", "", "HTTP(S) directory serving the root certificate and CRL")
	pqcOnly := flag.Bool("pqc-only", false, "offer only MLKEM1024 to the management listener")
	flag.Parse()

	origin, err := url.Parse(*address)
	if err != nil || origin.Scheme != "https" || origin.Hostname() == "" || origin.User != nil ||
		(origin.Path != "" && origin.Path != "/") || origin.RawQuery != "" || origin.Fragment != "" {
		log.Fatal("set -addr to the trusted OpenBao HTTPS origin")
	}
	if !simplePathSegment(*transitMount) || !simplePathSegment(*transitKey) {
		log.Fatal("use one path segment for the Transit mount and key names")
	}
	origin.Path = "/v1/" + *transitMount + "/sign/" + *transitKey
	if strings.TrimSpace(*commonName) == "" {
		log.Fatal("provide the root certificate common name")
	}
	notBefore := time.Now().UTC().Truncate(time.Second).Add(-30 * time.Second)
	if *years < 1 || *years > 9999-notBefore.Year() {
		log.Fatal("set -years to a positive number within the X.509 certificate date range")
	}
	intermediate := *issuerFile != "" || *csrFile != "" || *publicationBase != ""
	if intermediate && (*issuerFile == "" || *csrFile == "" || *publicationBase == "") {
		log.Fatal("intermediate signing requires -issuer-cert, -csr, and -publication-base")
	}
	trustPEM, err := os.ReadFile(*caFile)
	if err != nil {
		log.Fatal(err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(trustPEM) {
		log.Fatal("the management trust file contains no PEM certificates")
	}
	public, err := readPublicKey(*keyRecord, *transitKey)
	if err != nil {
		log.Fatal(err)
	}
	tokenBytes, err := io.ReadAll(io.LimitReader(os.Stdin, 16<<10))
	if err != nil {
		log.Fatal(err)
	}
	token := strings.TrimSpace(string(tokenBytes))
	if token == "" || strings.ContainsAny(token, " \t\r\n") {
		log.Fatal("provide one OpenBao signing token on standard input")
	}
	config := &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS13}
	if *pqcOnly {
		config.CurvePreferences = []tls.CurveID{tls.MLKEM1024}
	}
	client := &http.Client{
		Transport:     &http.Transport{TLSClientConfig: config},
		Timeout:       20 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse },
	}
	signer := transitSigner{client: client, url: origin.String(), token: token, public: public}
	var template, issuer *x509.Certificate
	if intermediate {
		template, issuer, public, err = intermediateTemplate(signer, *issuerFile, *csrFile, *commonName, *publicationBase, notBefore, *years)
	} else {
		template, err = caTemplate(public, *commonName, notBefore, notBefore.AddDate(*years, 0, 0))
		issuer = template
	}
	if err != nil {
		log.Fatal(err)
	}
	der, err := x509.CreateCertificate(rand.Reader, template, issuer, public, signer)
	if err != nil {
		log.Fatal(err)
	}
	if err := pem.Encode(os.Stdout, &pem.Block{Type: "CERTIFICATE", Bytes: der}); err != nil {
		log.Fatal(err)
	}
}
