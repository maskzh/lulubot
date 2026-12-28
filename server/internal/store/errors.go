package store

import (
	"errors"
	"fmt"
)

var (
	ErrNotFound                 = errors.New("store: 目标实体不存在")                                                      // ErrNotFound 目标实体不存在（如已被删 Bot、任务、会话、调度或看板）。
	ErrPreconditionFailed       = errors.New("store: 前置条件不满足")                                                      // ErrPreconditionFailed 业务条件不成立（如状态不符、参数前置约束未满足）。
	ErrTxReentrant              = errors.New("store: 事务回调内禁止重入 Store")                                              // ErrTxReentrant 事务回调内重入调用 Store（回调必须保持纯净，禁止任何 IO 或重入）。
	ErrLegacyDataNeedsMigration = errors.New("检测到旧版 JSON 数据，请先运行 python3 scripts/oneoff/migrate_json_to_sqlite.py") // ErrLegacyDataNeedsMigration 检测到旧版 JSON 数据，须先运行一次性 Python 迁移脚本。
	// ErrIllegalTransition 任务状态迁移非法（包装 ErrPreconditionFailed 供统一判定）。
	ErrIllegalTransition = fmt.Errorf("%w：非法的任务状态迁移", ErrPreconditionFailed)
)
