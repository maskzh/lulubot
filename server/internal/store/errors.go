package store

import "errors"

// Store 错误分层常量：调用方按错误类别区分不存在、业务条件不满足与底层 SQL/IO 错误。
var (
	// ErrNotFound 目标实体不存在（如已被删 Bot、任务、话题、调度或看板）。
	ErrNotFound = errors.New("store: 目标实体不存在")
	// ErrPreconditionFailed 业务条件不成立（如状态不符、参数前置约束未满足）。
	ErrPreconditionFailed = errors.New("store: 前置条件不满足")
	// ErrTxReentrant 事务回调内重入调用 Store（回调必须保持纯净，禁止任何 IO 或重入）。
	ErrTxReentrant = errors.New("store: 事务回调内禁止重入 Store")
)
