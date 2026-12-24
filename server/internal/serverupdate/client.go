package serverupdate

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"sync"
	"time"
)

const feedBase = "https://alreadyontv.com/updates/server/"

// Client caches verified metadata independently per channel. An intermittent
// fetch failure cannot extend a signed document's expiration or replace it
// with an older build observed during the lifetime of this process.
type Client struct {
	key   ed25519.PublicKey
	http  *http.Client
	base  string
	now   func() time.Time
	mu    sync.Mutex
	cache map[string]cachedFeed
}

type cachedFeed struct {
	manifest Manifest
	recheck  time.Time
	err      error
}

func NewClient(key ed25519.PublicKey) *Client {
	return &Client{
		key: slices.Clone(key), base: feedBase, now: time.Now, cache: make(map[string]cachedFeed),
		http: &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
	}
}

func (c *Client) Feed(ctx context.Context, channel string) (Manifest, error) {
	if !ValidChannel(channel) || len(c.key) != ed25519.PublicKeySize {
		return Manifest{}, errors.New("update channel or trust key is unavailable")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	entry := c.cache[channel]
	now := c.now()
	if !now.Before(entry.recheck) {
		m, err := c.fetch(ctx, channel)
		now = c.now()
		if err == nil && (m.Build < entry.manifest.Build || (m.Build == entry.manifest.Build && !sameBuild(m, entry.manifest))) {
			err = errors.New("update feed build moved backwards or changed identity")
		}
		if err == nil {
			entry = cachedFeed{manifest: m, recheck: earlier(now.Add(5*time.Minute), m.ExpiresAt)}
		} else {
			entry.err, entry.recheck = err, now.Add(time.Minute)
		}
		c.cache[channel] = entry
	}
	if entry.manifest.ExpiresAt.After(now) {
		m := entry.manifest
		m.Artifacts = slices.Clone(m.Artifacts)
		return m, nil
	}
	if entry.err != nil {
		return Manifest{}, entry.err
	}
	return Manifest{}, errors.New("cached update feed expired")
}

func earlier(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

func sameBuild(a, b Manifest) bool {
	return a.Version == b.Version && a.Revision == b.Revision && slices.Equal(a.Artifacts, b.Artifacts)
}

func (c *Client) fetch(ctx context.Context, channel string) (Manifest, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.base+channel+".json", nil)
	if err != nil {
		return Manifest{}, err
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return Manifest{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return Manifest{}, fmt.Errorf("update feed returned HTTP %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, MaxFeedBytes+1))
	if err != nil {
		return Manifest{}, err
	}
	m, err := Verify(raw, c.key, c.now())
	if err == nil && m.Channel != channel {
		err = errors.New("signed update feed does not match requested channel")
	}
	return m, err
}
