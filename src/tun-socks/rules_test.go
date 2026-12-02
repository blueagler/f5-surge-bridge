package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

func TestRuleBatches(t *testing.T) {
	vpn := tunnel{protocols: map[tcpip.NetworkProtocolNumber]bool{ipv4.ProtocolNumber: true}}
	env := map[string]string{"CISCO_IPV6_SPLIT_INC": "invalid-but-disabled"}
	render := func() ([]ruleFile, error) {
		return vpn.renderSplitRules(func(key string) (string, bool) {
			value, ok := env[key]
			return value, ok
		})
	}
	files, err := render()
	if err != nil || len(files) != 2 || strings.Count(string(files[0].data), "\n") != 1 || strings.Count(string(files[1].data), "\n") != 1 {
		t.Fatalf("empty pair: %v, %v", files, err)
	}
	for _, input := range []string{"", "invalid", "-1", "65537", "1"} {
		env["CISCO_SPLIT_INC"] = input
		if files, err := render(); err == nil || files != nil {
			t.Fatalf("incomplete input %q published: %v", input, files)
		}
	}
	env["CISCO_SPLIT_INC_0_ADDR"] = "10.0.0.7"
	env["CISCO_SPLIT_INC_0_MASKLEN"] = "8"
	env["CISCO_DEF_DOMAIN"] = "example..test"
	if _, err := render(); err == nil {
		t.Fatal("invalid domain accepted")
	}
	env["CISCO_DEF_DOMAIN"] = "example.test."
	files, err = render()
	if err != nil || !strings.Contains(string(files[0].data), "IP-CIDR,10.0.0.0/8,no-resolve\n") ||
		!strings.Contains(string(files[0].data), "DOMAIN-SUFFIX,example.test\n") {
		t.Fatalf("valid routes: %v, %v", files, err)
	}
	dir := t.TempDir()
	helper := "00000000-0000-4000-8000-000000000000"
	if err := publishBatch(dir, helper, files, func(path string, data []byte, mode os.FileMode) error {
		if filepath.Base(path) == "exclude.list" {
			return os.ErrPermission
		}
		return os.WriteFile(path, data, mode)
	}); !errors.Is(err, os.ErrPermission) {
		t.Fatalf("second write: %v", err)
	}
	if found, err := os.ReadDir(dir); err != nil || len(found) != 0 {
		t.Fatalf("incomplete pair visible: %v, %v", found, err)
	}
	if err := publishBatch(dir, helper, files, os.WriteFile); err != nil {
		t.Fatal(err)
	}
	for _, file := range files {
		data, err := os.ReadFile(filepath.Join(dir, helper, file.name))
		if err != nil || string(data) != string(file.data) {
			t.Fatalf("published %s: %q, %v", file.name, data, err)
		}
	}
}

func TestHelperRegistrationHoldsNamedLock(t *testing.T) {
	dir := t.TempDir()
	id := "00000000-0000-4000-8000-000000000000"
	writer, err := registerHelper(dir, id)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	reader, err := os.Open(filepath.Join(dir, id))
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	if err := unix.Flock(int(reader.Fd()), unix.LOCK_EX|unix.LOCK_NB); !errors.Is(err, unix.EWOULDBLOCK) {
		t.Fatalf("named registration was unlocked: %v", err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(reader.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatalf("named registration stayed locked: %v", err)
	}
}
