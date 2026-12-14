package appstore

import (
	"context"
	"errors"
	"fmt"
	"strings"
)

// GetVersionMetadataVolumeOnly is the batch display-version resolver's
// fast path: it goes straight to the volume-store endpoint (skipping the
// bag fetch and the ent/download attempt that sendDownloadProduct tries
// first — for pinned historical versions that attempt usually comes back
// empty, so it is pure overhead per version), then reads the IPA's own
// Info.plist via ranged requests like GetVersionMetadata (the download
// API's metadata display string can be stale and is never trusted here).
// Non-iPhone/iPad platforms fall back to GetVersionMetadata unchanged.
func (t *appstore) GetVersionMetadataVolumeOnly(input GetVersionMetadataInput) (GetVersionMetadataOutput, error) {
	platform := input.Platform
	if platform == "" {
		platform = PlatformIPhone
	}
	if platform != PlatformIPhone && platform != PlatformIPad {
		return t.GetVersionMetadata(input)
	}

	ctx := input.Context
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return GetVersionMetadataOutput{}, fmt.Errorf("download request canceled: %w", err)
	}

	macAddr, err := t.machine.MacAddress()
	if err != nil {
		return GetVersionMetadataOutput{}, fmt.Errorf("failed to get mac address: %w", err)
	}
	guid := strings.ReplaceAll(strings.ToUpper(macAddr), ":", "")

	volumeStore := t.volumeStoreEndpoint(input.Account)
	res, err := t.sendCommerceDownloadRequest(ctx, t.downloadProductRequest(volumeStore, input.Account, input.App, guid, input.VersionID), guid)
	if err != nil {
		return GetVersionMetadataOutput{}, fmt.Errorf("failed to send http request: %w", err)
	}

	if res.Data.FailureType == FailureTypePasswordTokenExpired || res.Data.FailureType == FailureTypeSignInRequired {
		return GetVersionMetadataOutput{}, ErrPasswordTokenExpired
	}
	if res.Data.FailureType == FailureTypeLicenseNotFound {
		return GetVersionMetadataOutput{}, ErrLicenseRequired
	}
	if res.Data.CustomerMessage != "" && (res.Data.FailureType != "" || len(res.Data.Items) == 0) {
		return GetVersionMetadataOutput{}, NewErrorWithMetadata(fmt.Errorf("received error: %s", res.Data.CustomerMessage), res)
	}
	if res.Data.FailureType != "" {
		return GetVersionMetadataOutput{}, NewErrorWithMetadata(fmt.Errorf("received error: %s", res.Data.FailureType), res)
	}
	if len(res.Data.Items) == 0 {
		return GetVersionMetadataOutput{}, NewErrorWithMetadata(errors.New("invalid response"), res)
	}

	item := res.Data.Items[0]
	metadata, err := t.readVersionMetadataFromIPA(item.URL)
	if err != nil {
		return GetVersionMetadataOutput{}, fmt.Errorf("failed to read version metadata: %w", err)
	}
	return GetVersionMetadataOutput(metadata), nil
}
