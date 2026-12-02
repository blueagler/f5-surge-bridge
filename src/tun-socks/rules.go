package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"fmt"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
)

type routeRules struct {
	environment string
	protocol    tcpip.NetworkProtocolNumber
	kind        string
}

var runIDPattern = regexp.MustCompile(`^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)
var domainLabel = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)

type ruleFile struct {
	name string
	data []byte
}

func (t *tunnel) renderSplitRules(lookup func(string) (string, bool)) ([]ruleFile, error) {
	sets := []struct {
		suffix  string
		heading string
		domains bool
		routes  []routeRules
	}{
		{
			suffix:  "split",
			heading: "Derived from F5 BIG-IP protocol options",
			domains: true,
			routes: []routeRules{
				{"CISCO_SPLIT_INC", ipv4.ProtocolNumber, "IP-CIDR"},
				{"CISCO_IPV6_SPLIT_INC", ipv6.ProtocolNumber, "IP-CIDR6"},
			},
		},
		{
			suffix:  "exclude",
			heading: "Derived from F5 BIG-IP split-exclude options",
			routes: []routeRules{
				{"CISCO_SPLIT_EXC", ipv4.ProtocolNumber, "IP-CIDR"},
				{"CISCO_IPV6_SPLIT_EXC", ipv6.ProtocolNumber, "IP-CIDR6"},
			},
		},
	}
	var files []ruleFile
	for _, set := range sets {
		var contents bytes.Buffer
		fmt.Fprintf(&contents, "# %s\n", set.heading)
		if set.domains {
			domains, _ := lookup("CISCO_DEF_DOMAIN")
			for _, domain := range strings.Fields(domains) {
				domain = strings.TrimSuffix(domain, ".")
				if len(domain) > 253 {
					return nil, fmt.Errorf("invalid split domain length")
				}
				for _, label := range strings.Split(domain, ".") {
					if !domainLabel.MatchString(label) {
						return nil, fmt.Errorf("invalid split domain label")
					}
				}
				fmt.Fprintf(&contents, "DOMAIN-SUFFIX,%s\n", domain)
			}
		}
		for _, route := range set.routes {
			if !t.protocols[route.protocol] {
				continue
			}
			value, exists := lookup(route.environment)
			if !exists {
				continue
			}
			count, err := strconv.Atoi(value)
			if err != nil || count < 0 || count > 65536 {
				return nil, fmt.Errorf("invalid %s count", route.environment)
			}
			for i := 0; i < count; i++ {
				address, _ := lookup(fmt.Sprintf("%s_%d_ADDR", route.environment, i))
				mask, _ := lookup(fmt.Sprintf("%s_%d_MASKLEN", route.environment, i))
				prefix, err := netip.ParsePrefix(address + "/" + mask)
				if err != nil || networkProtocol(prefix.Addr()) != route.protocol {
					return nil, fmt.Errorf("invalid %s entry %d", route.environment, i)
				}
				fmt.Fprintf(&contents, "%s,%s,no-resolve\n", route.kind, prefix.Masked())
			}
		}
		files = append(files, ruleFile{set.suffix + ".list", contents.Bytes()})
	}
	return files, nil
}

func registerHelper(directory, helperID string) (*os.File, error) {
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, err
	}
	file, err := os.CreateTemp(directory, ".register-")
	if err != nil {
		return nil, err
	}
	defer os.Remove(file.Name())
	if err = unix.Flock(int(file.Fd()), unix.LOCK_EX); err == nil {
		err = os.Rename(file.Name(), filepath.Join(directory, helperID))
	}
	if err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func publishBatch(directory, helperID string, files []ruleFile, write func(string, []byte, os.FileMode) error) error {
	if err := os.MkdirAll(directory, 0700); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(directory, ".batch-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	for _, file := range files {
		if err := write(filepath.Join(stage, file.name), file.data, 0600); err != nil {
			return err
		}
	}
	return os.Rename(stage, filepath.Join(directory, helperID))
}

func (t *tunnel) runRulePublisher(ctx context.Context, runID string) {
	var id [16]byte
	rand.Read(id[:])
	id[6] = id[6]&0x0f | 0x40
	id[8] = id[8]&0x3f | 0x80
	helperID := fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:])
	var lock *os.File
	defer func() {
		if lock != nil {
			lock.Close()
		}
	}()
	// OpenConnect gives each script invocation its own immutable environment.
	files, renderErr := t.renderSplitRules(os.LookupEnv)
	for delay := time.Second; ctx.Err() == nil; delay = min(2*delay, 30*time.Second) {
		home, err := os.UserHomeDir()
		root := filepath.Join(home, "Library", "Application Support", "UWVPN", "rules")
		if err == nil && lock == nil {
			lock, err = registerHelper(filepath.Join(root, "live", runID), helperID)
		}
		if err == nil {
			err = renderErr
		}
		if err == nil {
			err = publishBatch(filepath.Join(root, "incoming", runID), helperID, files, os.WriteFile)
		}
		if err == nil {
			<-ctx.Done()
			return
		}
		log.Printf("rule publication pending: %v", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
	}
}
