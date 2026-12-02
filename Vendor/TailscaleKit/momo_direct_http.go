// Copyright (c) MoMo Agent contributors. SPDX-License-Identifier: BSD-3-Clause
package main

/*
#include <errno.h>
#include <stdlib.h>
*/
import "C"
import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

const (
	momoDirectErrGeneric   C.int = -1
	momoDirectErrTimeout   C.int = -2
	momoDirectErrCanceled  C.int = -3
	momoDirectErrLink      C.int = -4
	momoDirectErrInvalid   C.int = -5
	momoDirectErrBadHandle C.int = -6
)

type momoDirectReq struct {
	Peer      string            `json:"peer"`
	Method    string            `json:"method"`
	Path      string            `json:"path"`
	Headers   map[string]string `json:"headers,omitempty"`
	Lane      string            `json:"lane,omitempty"`
	ResetLane bool              `json:"reset_lane,omitempty"`
	TimeoutMs int               `json:"timeout_ms,omitempty"`
}

type momoDirectMeta struct {
	Status      int    `json:"status"`
	ContentType string `json:"content_type,omitempty"`
	RetryAfter  string `json:"retry_after,omitempty"`
	Proto       string `json:"proto,omitempty"`
}

type momoDirectStream struct {
	sd       C.int
	mu       sync.Mutex
	canceled bool
	body     io.ReadCloser
	cancel   context.CancelFunc
	onClose  func()
}

func (st *momoDirectStream) attachCancel(cancel context.CancelFunc, onClose func()) bool {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.canceled {
		return false
	}
	st.cancel = cancel
	st.onClose = onClose
	return true
}

func (st *momoDirectStream) attachBody(body io.ReadCloser) bool {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.canceled {
		return false
	}
	st.body = body
	return true
}

func (st *momoDirectStream) currentBody() io.ReadCloser {
	st.mu.Lock()
	defer st.mu.Unlock()
	return st.body
}

func (st *momoDirectStream) close() {
	st.mu.Lock()
	if st.canceled {
		st.mu.Unlock()
		return
	}
	st.canceled = true
	cancel := st.cancel
	body := st.body
	onClose := st.onClose
	st.cancel = nil
	st.body = nil
	st.onClose = nil
	st.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if body != nil {
		_ = body.Close()
	}
	if onClose != nil {
		onClose()
	}
}

func allocDirectHTTPStream(sd C.int) C.int {
	st := &momoDirectStream{sd: sd}
	momoDirectStreams.mu.Lock()
	id := momoDirectStreams.next
	momoDirectStreams.next++
	if momoDirectStreams.next <= 0 {
		momoDirectStreams.next = 1
	}
	for momoDirectStreams.m[id] != nil {
		id++
		if id <= 0 {
			id = 1
		}
	}
	momoDirectStreams.m[id] = st
	momoDirectStreams.mu.Unlock()
	return id
}

var momoDirectStreams = struct {
	mu   sync.Mutex
	next C.int
	m    map[C.int]*momoDirectStream
}{
	next: 1,
	m:    make(map[C.int]*momoDirectStream),
}

func classifyDirectError(err error, timedOut bool) C.int {
	if timedOut || errors.Is(err, context.DeadlineExceeded) {
		return momoDirectErrTimeout
	}
	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		return momoDirectErrTimeout
	}
	if errors.Is(err, context.Canceled) {
		return momoDirectErrCanceled
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, net.ErrClosed) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) {
		return momoDirectErrLink
	}
	msg := strings.ToLower(err.Error())
	if strings.Contains(msg, "timeout") || strings.Contains(msg, "deadline") {
		return momoDirectErrTimeout
	}
	if strings.Contains(msg, "reset") || strings.Contains(msg, "refused") ||
		strings.Contains(msg, "closed") || strings.Contains(msg, "broken pipe") ||
		strings.Contains(msg, "eof") || strings.Contains(msg, "could not be established") {
		return momoDirectErrLink
	}
	return momoDirectErrGeneric
}

func closeMoMoDirectStreams(sd C.int) {
	momoDirectStreams.mu.Lock()
	var victims []*momoDirectStream
	for id, st := range momoDirectStreams.m {
		if st.sd == sd {
			delete(momoDirectStreams.m, id)
			victims = append(victims, st)
		}
	}
	momoDirectStreams.mu.Unlock()
	for _, st := range victims {
		st.close()
	}
}

func openDirectHTTPStream(sd C.int, bridge *momoClientBridge, spec momoDirectReq, bodyBytes []byte) (C.int, momoDirectMeta, C.int, error) {
	return openDirectHTTPStreamWithID(sd, 0, bridge, spec, bodyBytes)
}

func openDirectHTTPStreamWithID(sd C.int, preallocID C.int, bridge *momoClientBridge, spec momoDirectReq, bodyBytes []byte) (C.int, momoDirectMeta, C.int, error) {
	var st *momoDirectStream
	id := preallocID
	if id > 0 {
		momoDirectStreams.mu.Lock()
		st = momoDirectStreams.m[id]
		momoDirectStreams.mu.Unlock()
		if st == nil {
			// Already cancelled/closed before open started.
			return 0, momoDirectMeta{}, momoDirectErrCanceled, context.Canceled
		}
	} else {
		id = allocDirectHTTPStream(sd)
		momoDirectStreams.mu.Lock()
		st = momoDirectStreams.m[id]
		momoDirectStreams.mu.Unlock()
	}

	cleanupFailed := func() {
		closeDirectHTTPStream(id)
	}

	peer, err := bridge.validatePeer(spec.Peer)
	if err != nil {
		cleanupFailed()
		return 0, momoDirectMeta{}, momoDirectErrInvalid, err
	}
	method := strings.ToUpper(strings.TrimSpace(spec.Method))
	if method == "" {
		method = http.MethodGet
	}
	path := spec.Path
	if !strings.HasPrefix(path, "/") || strings.HasPrefix(path, "//") ||
		strings.ContainsAny(path, "#\r\n") {
		cleanupFailed()
		return 0, momoDirectMeta{}, momoDirectErrInvalid, errors.New("invalid request path")
	}

	laneName := strings.ToLower(strings.TrimSpace(spec.Lane))
	var lane *momoLaneTransport
	var cleanupOnClose func()
	if laneName == momoProbeLane {
		probeLane := newMoMoLaneTransport(bridge.dial, bridge.legacyPeers, momoProbeDialTimeout, true)
		lane = probeLane
		cleanupOnClose = probeLane.close
	} else {
		lane = bridge.lanes[laneName]
		if lane == nil {
			lane = bridge.lanes["bulk"]
		}
		if spec.ResetLane {
			lane.reset()
		}
	}

	ctx, cancel := context.WithCancel(bridge.baseCtx)
	if !st.attachCancel(cancel, cleanupOnClose) {
		cancel()
		if cleanupOnClose != nil {
			cleanupOnClose()
		}
		cleanupFailed()
		return 0, momoDirectMeta{}, momoDirectErrCanceled, context.Canceled
	}

	var bodyReader io.Reader
	if len(bodyBytes) > 0 {
		bodyReader = bytes.NewReader(bodyBytes)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://"+peer+path, bodyReader)
	if err != nil {
		cleanupFailed()
		return 0, momoDirectMeta{}, momoDirectErrInvalid, err
	}
	req.Host = peer
	if len(bodyBytes) > 0 {
		req.ContentLength = int64(len(bodyBytes))
	}
	for k, v := range spec.Headers {
		lower := strings.ToLower(strings.TrimSpace(k))
		if lower == "" || lower == "host" || lower == "content-length" ||
			lower == strings.ToLower(momoLocalProxyAuthHeader) ||
			lower == strings.ToLower(momoTailnetPeerHeader) ||
			lower == strings.ToLower(momoLaneHeader) ||
			lower == strings.ToLower(momoResetLaneHeader) {
			continue
		}
		req.Header.Set(k, v)
	}

	var headerTimer *time.Timer
	var timedOut atomic.Bool
	if spec.TimeoutMs > 0 {
		headerTimer = time.AfterFunc(time.Duration(spec.TimeoutMs)*time.Millisecond, func() {
			timedOut.Store(true)
			cancel()
		})
	}
	resp, err := lane.RoundTrip(req)
	if headerTimer != nil {
		headerTimer.Stop()
	}
	if err != nil {
		cleanupFailed()
		return 0, momoDirectMeta{}, classifyDirectError(err, timedOut.Load()), err
	}

	if !st.attachBody(resp.Body) {
		_ = resp.Body.Close()
		cleanupFailed()
		return 0, momoDirectMeta{}, momoDirectErrCanceled, context.Canceled
	}

	contentType := resp.Header.Get("Content-Type")
	if idx := strings.IndexByte(contentType, ';'); idx >= 0 {
		contentType = strings.TrimSpace(contentType[:idx])
	}
	meta := momoDirectMeta{
		Status:      resp.StatusCode,
		ContentType: contentType,
		RetryAfter:  resp.Header.Get("Retry-After"),
		Proto:       resp.Proto,
	}
	return id, meta, 0, nil
}

func readDirectHTTPStream(streamID C.int, buf []byte) (int, C.int) {
	momoDirectStreams.mu.Lock()
	st := momoDirectStreams.m[streamID]
	momoDirectStreams.mu.Unlock()
	if st == nil {
		return 0, momoDirectErrBadHandle
	}
	body := st.currentBody()
	if body == nil {
		return 0, momoDirectErrCanceled
	}
	if len(buf) == 0 {
		return 0, 0
	}
	n, err := body.Read(buf)
	if n > 0 {
		return n, 0
	}
	if err == io.EOF {
		return 0, 0
	}
	if err != nil {
		return 0, classifyDirectError(err, false)
	}
	return 0, 0
}

func closeDirectHTTPStream(streamID C.int) C.int {
	momoDirectStreams.mu.Lock()
	st := momoDirectStreams.m[streamID]
	delete(momoDirectStreams.m, streamID)
	momoDirectStreams.mu.Unlock()
	if st == nil {
		return 0
	}
	st.close()
	return 0
}

//export TsnetMoMoStreamAlloc
func TsnetMoMoStreamAlloc(sd C.int) C.int {
	if getServer(sd) == nil {
		return momoDirectErrBadHandle
	}
	return allocDirectHTTPStream(sd)
}

//export TsnetMoMoStreamOpenWithID
func TsnetMoMoStreamOpenWithID(sd C.int, preallocID C.int, reqJSON *C.char, body *C.uchar, bodyLen C.size_t, metaOut **C.char) C.int {
	if reqJSON == nil || metaOut == nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		return momoDirectErrInvalid
	}
	*metaOut = nil
	s := getServer(sd)
	if s == nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		return momoDirectErrBadHandle
	}
	var spec momoDirectReq
	if err := json.Unmarshal([]byte(C.GoString(reqJSON)), &spec); err != nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		s.recErr(err)
		return momoDirectErrInvalid
	}
	bridge, err := getOrCreateClientBridge(sd, s)
	if err != nil {
		if preallocID > 0 {
			closeDirectHTTPStream(preallocID)
		}
		s.recErr(err)
		return momoDirectErrGeneric
	}
	var bodyBytes []byte
	if bodyLen > 0 && body != nil {
		bodyBytes = C.GoBytes(unsafe.Pointer(body), C.int(bodyLen))
	}
	id, meta, code, openErr := openDirectHTTPStreamWithID(sd, preallocID, bridge, spec, bodyBytes)
	if openErr != nil {
		s.recErr(openErr)
		return code
	}
	encoded, err := json.Marshal(meta)
	if err != nil {
		closeDirectHTTPStream(id)
		s.recErr(err)
		return momoDirectErrGeneric
	}
	*metaOut = C.CString(string(encoded))
	return id
}

//export TsnetMoMoStreamOpen
func TsnetMoMoStreamOpen(sd C.int, reqJSON *C.char, body *C.uchar, bodyLen C.size_t, metaOut **C.char) C.int {
	return TsnetMoMoStreamOpenWithID(sd, 0, reqJSON, body, bodyLen, metaOut)
}

//export TsnetMoMoStreamRead
func TsnetMoMoStreamRead(streamID C.int, buf *C.uchar, bufLen C.size_t) C.int {
	if buf == nil || bufLen == 0 {
		return momoDirectErrInvalid
	}
	slice := unsafe.Slice((*byte)(unsafe.Pointer(buf)), bufLen)
	n, code := readDirectHTTPStream(streamID, slice)
	if code != 0 {
		return code
	}
	return C.int(n)
}

//export TsnetMoMoStreamClose
func TsnetMoMoStreamClose(streamID C.int) C.int {
	return closeDirectHTTPStream(streamID)
}

//export TsnetMoMoResetLane
func TsnetMoMoResetLane(sd C.int, laneName *C.char) C.int {
	s := getServer(sd)
	if s == nil {
		return momoDirectErrBadHandle
	}
	momoClientBridges.Lock()
	bridge := momoClientBridges.m[sd]
	momoClientBridges.Unlock()
	if bridge == nil {
		return 0
	}
	name := ""
	if laneName != nil {
		name = strings.ToLower(strings.TrimSpace(C.GoString(laneName)))
	}
	if name == "" || name == "*" {
		bridge.resetUpstream()
		return 0
	}
	if lane := bridge.lanes[name]; lane != nil {
		lane.reset()
	}
	return 0
}
