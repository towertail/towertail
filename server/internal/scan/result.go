package scan

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"

	"github.com/towertail/sampler/pkg/schema"
)

// ReadResult decodes the gzip body of a scan result with the limit
// MaxResultJSONBytes. Errors: ErrBadInput, ErrTooLarge.
func ReadResult(gz []byte) (schema.ScanResult, error) {
	var r schema.ScanResult
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return r, fmt.Errorf("%w: body is not gzip", ErrBadInput)
	}
	defer zr.Close()
	lr := &io.LimitedReader{R: zr, N: MaxResultJSONBytes + 1}
	err = json.NewDecoder(lr).Decode(&r)
	switch {
	case lr.N <= 0:
		return r, ErrTooLarge
	case err != nil:
		return r, fmt.Errorf("%w: %v", ErrBadInput, err)
	}
	return r, nil
}
