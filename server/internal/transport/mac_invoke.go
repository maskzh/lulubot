package transport

import (
	"context"
	"errors"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// Mac 反向调用常量与标准错误。
const (
	// DefaultMacInvokeTimeout 等待在线 Mac App 执行系统能力并回传结果的默认超时（60 秒，含系统授权弹窗）。
	DefaultMacInvokeTimeout = 60 * time.Second
)

var (
	// ErrNoMacProvider 当前没有在线的 Mac App 连接，无法执行 Mac 系统能力。
	ErrNoMacProvider = errors.New("Lulu Bot 主应用未连接，无法使用 Mac 系统能力，请确认 Lulu Bot 已打开")
	// ErrMacProviderDisconnected 执行期间承接调用的 Mac App 断开连接。
	ErrMacProviderDisconnected = errors.New("Lulu Bot 主应用已断开，请重试")
	// ErrMacInvokeTimeout 等待 Mac App 回传执行结果超时。
	ErrMacInvokeTimeout = errors.New("Lulu Bot 主应用未响应，请确认 Lulu Bot 已打开并在菜单栏运行")
)

type macCallOutcome struct {
	resp protocol.SystemActionResponse
	err  error
}

type pendingMacCall struct {
	providerID uint64
	ch         chan macCallOutcome
}

// HasMacProvider 返回当前是否存在至少一个在线的 Mac App（client == "app"）连接。
func (s *Server) HasMacProvider() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.macProviders) > 0
}

// InvokeMac 向最近连上的在线 Mac App 连接发送反向 invoke 帧，并阻塞等待 macResult 回传或超时。
func (s *Server) InvokeMac(ctx context.Context, req protocol.SystemActionRequest) (protocol.SystemActionResponse, error) {
	if req.ID == "" {
		req.ID = util.NewUUID()
	}
	if req.CreatedAt.IsZero() {
		req.CreatedAt = protocol.NowTimestamp()
	}
	if req.Arguments == nil {
		req.Arguments = map[string]string{}
	}

	s.mu.Lock()
	if len(s.macProviders) == 0 {
		s.mu.Unlock()
		return protocol.SystemActionResponse{}, ErrNoMacProvider
	}
	providerID := s.macProviders[len(s.macProviders)-1]
	providerConn := s.conns[providerID]
	if providerConn == nil {
		s.removeMacProviderLocked(providerID)
		s.mu.Unlock()
		return protocol.SystemActionResponse{}, ErrNoMacProvider
	}
	call := &pendingMacCall{
		providerID: providerID,
		ch:         make(chan macCallOutcome, 1),
	}
	s.pendingMacCalls[req.ID] = call
	s.mu.Unlock()

	providerConn.SendFrame(protocol.NewInvokeFrame(req))

	timeout := s.cfg.MacInvokeTimeout
	if timeout <= 0 {
		timeout = DefaultMacInvokeTimeout
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()

	select {
	case outcome := <-call.ch:
		return outcome.resp, outcome.err
	case <-timer.C:
		s.cancelPendingMacCall(req.ID)
		return protocol.SystemActionResponse{}, ErrMacInvokeTimeout
	case <-ctx.Done():
		s.cancelPendingMacCall(req.ID)
		return protocol.SystemActionResponse{}, ctx.Err()
	case <-s.doneCh:
		s.cancelPendingMacCall(req.ID)
		return protocol.SystemActionResponse{}, ErrMacProviderDisconnected
	}
}

// CompleteMacCall 将客户端通过 macResult 回传的结果交付给等待中的 InvokeMac 调用方。
func (s *Server) CompleteMacCall(resp protocol.SystemActionResponse) bool {
	if resp.ID == "" {
		return false
	}
	s.mu.Lock()
	call, ok := s.pendingMacCalls[resp.ID]
	if ok {
		delete(s.pendingMacCalls, resp.ID)
	}
	s.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case call.ch <- macCallOutcome{resp: resp}:
	default:
	}
	return true
}

func (s *Server) cancelPendingMacCall(id string) {
	s.mu.Lock()
	delete(s.pendingMacCalls, id)
	s.mu.Unlock()
}

func (s *Server) registerMacProviderLocked(connID uint64) {
	s.removeMacProviderLocked(connID)
	s.macProviders = append(s.macProviders, connID)
}

func (s *Server) removeMacProviderLocked(connID uint64) {
	if len(s.macProviders) == 0 {
		return
	}
	kept := s.macProviders[:0]
	for _, id := range s.macProviders {
		if id != connID {
			kept = append(kept, id)
		}
	}
	s.macProviders = kept
}

func (s *Server) failMacCallsForProviderLocked(connID uint64) []*pendingMacCall {
	var failed []*pendingMacCall
	for id, call := range s.pendingMacCalls {
		if call.providerID == connID {
			delete(s.pendingMacCalls, id)
			failed = append(failed, call)
		}
	}
	return failed
}

func (s *Server) failAllPendingMacCallsLocked() []*pendingMacCall {
	failed := make([]*pendingMacCall, 0, len(s.pendingMacCalls))
	for id, call := range s.pendingMacCalls {
		delete(s.pendingMacCalls, id)
		failed = append(failed, call)
	}
	return failed
}

func notifyMacCallsError(calls []*pendingMacCall, err error) {
	for _, call := range calls {
		select {
		case call.ch <- macCallOutcome{err: err}:
		default:
		}
	}
}
