package serverupdate

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"time"
)

const releaseAssetsAPI = "https://api.github.com/repos/" + Repository + "/releases/assets/"

// Download writes the exact signed bytes to dest. Callers must discard their
// staging file on any error and may only install it after this check succeeds.
func Download(ctx context.Context, artifact Artifact, dest io.Writer) error {
	client := &http.Client{Timeout: 5 * time.Minute, CheckRedirect: releaseAssetRedirect}
	return download(ctx, client, releaseAssetsAPI, artifact, dest)
}

func releaseAssetRedirect(req *http.Request, via []*http.Request) error {
	switch req.URL.Host {
	case "release-assets.githubusercontent.com", "objects.githubusercontent.com":
		if len(via) < 4 && req.URL.Scheme == "https" && req.URL.User == nil {
			return nil
		}
	}
	return errors.New("unexpected GitHub release asset redirect")
}

func download(ctx context.Context, client *http.Client, base string, artifact Artifact, dest io.Writer) error {
	if artifact.AssetID == 0 || artifact.Size < 1 || artifact.Size >= 2<<30 || !digestPattern.MatchString(artifact.SHA256) {
		return errors.New("invalid signed release asset")
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+strconv.FormatUint(artifact.AssetID, 10), nil)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/octet-stream")
	req.Header.Set("X-GitHub-Api-Version", "2026-03-10")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("release download returned HTTP %d", resp.StatusCode)
	}
	hash := sha256.New()
	n, err := io.Copy(io.MultiWriter(hash, dest), io.LimitReader(resp.Body, artifact.Size+1))
	if err != nil {
		return err
	}
	if n != artifact.Size || hex.EncodeToString(hash.Sum(nil)) != artifact.SHA256 {
		return errors.New("release download differs from the signed size or SHA-256")
	}
	return nil
}
