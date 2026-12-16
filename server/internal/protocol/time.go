package protocol

import (
	"encoding/json"
	"fmt"
	"math"
	"reflect"
	"time"
)

// 时间格式与换算常量。
const (
	// WireTimeLayout 线协议统一使用的带毫秒 UTC RFC3339 时间格式。
	WireTimeLayout = "2006-01-02T15:04:05.000Z"
	// DiskTimeLayout 磁盘 JSON 文件兼容存量 Swift ISO8601 解码器的整秒 UTC 时间格式。
	DiskTimeLayout = "2006-01-02T15:04:05Z"
	// microsecondsPerSecond 每秒包含的微秒数（用于浮点数时间戳无损舍入）。
	microsecondsPerSecond = 1e6
	// nanosecondsPerMicrosecond 每微秒包含的纳秒数。
	nanosecondsPerMicrosecond = 1000
	// nanosecondsPerSecond 每秒包含的纳秒数。
	nanosecondsPerSecond = 1e9
)

// Timestamp 协议与持久化共用的时间戳类型：
// 默认（线协议）按带毫秒的 UTC RFC3339 编码；经 MarshalDisk 落盘时按整秒 UTC RFC3339 编码。
type Timestamp struct {
	time.Time
	diskWholeSecond bool
}

// NewTimestamp 从标准 time.Time 构造协议时间戳（统一转为 UTC）。
func NewTimestamp(t time.Time) Timestamp {
	return Timestamp{Time: t.UTC()}
}

// NowTimestamp 返回当前 UTC 时刻的协议时间戳。
func NowTimestamp() Timestamp {
	return NewTimestamp(time.Now())
}

// ParseTimestamp 解析带或不带亚秒、Z 或 ±HH:MM 偏移的 RFC3339 时间字符串。
func ParseTimestamp(raw string) (Timestamp, error) {
	t, err := time.Parse(time.RFC3339Nano, raw)
	if err != nil {
		return Timestamp{}, fmt.Errorf("无效的 RFC3339 时间字符串 %q: %w", raw, err)
	}
	return NewTimestamp(t), nil
}

// Equal 比较两个时间戳代表的时间点是否相等（忽略时区表示与落盘标记）。
func (ts Timestamp) Equal(other Timestamp) bool {
	return ts.Time.Equal(other.Time)
}

// MarshalJSON 将时间戳编码为 RFC3339 UTC 字符串。
func (ts Timestamp) MarshalJSON() ([]byte, error) {
	u := ts.Time.UTC()
	if ts.diskWholeSecond {
		return json.Marshal(u.Truncate(time.Second).Format(DiskTimeLayout))
	}
	// 按毫秒四舍五入，避免浮点转换产生的亚毫秒尾差造成 1ms 截断漂移
	rounded := u.Round(time.Millisecond)
	return json.Marshal(rounded.Format(WireTimeLayout))
}

// UnmarshalJSON 解码任意合法 RFC3339 字符串（兼容有无小数秒及任意时区偏移）。
func (ts *Timestamp) UnmarshalJSON(data []byte) error {
	var raw string
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	parsed, err := ParseTimestamp(raw)
	if err != nil {
		return err
	}
	*ts = parsed
	return nil
}

// UnixSecondsToTime 将磁盘 read-cursors.json 中的 Unix 秒浮点数转换为 UTC time.Time（按微秒舍入避免 IEEE-754 尾差）。
func UnixSecondsToTime(seconds float64) time.Time {
	sec, frac := math.Modf(seconds)
	usec := int64(math.Round(frac * microsecondsPerSecond))
	return time.Unix(int64(sec), usec*nanosecondsPerMicrosecond).UTC()
}

// TimeToUnixSeconds 将 time.Time 转换为磁盘 read-cursors.json 使用的 Unix 秒浮点数（保留亚秒精度）。
func TimeToUnixSeconds(t time.Time) float64 {
	u := t.UTC()
	return float64(u.Unix()) + float64(u.Nanosecond())/nanosecondsPerSecond
}

var timestampReflectType = reflect.TypeOf(Timestamp{})

// MarshalDisk 将包含 Timestamp 的数据结构按磁盘整秒 UTC RFC3339 规则编码为 JSON。
func MarshalDisk(v any, indent bool) ([]byte, error) {
	converted := cloneForDisk(reflect.ValueOf(v))
	var target any
	if converted.IsValid() {
		target = converted.Interface()
	}
	if indent {
		return json.MarshalIndent(target, "", "  ")
	}
	return json.Marshal(target)
}

func cloneForDisk(v reflect.Value) reflect.Value {
	if !v.IsValid() {
		return v
	}
	if v.Type() == timestampReflectType {
		ts := v.Interface().(Timestamp)
		return reflect.ValueOf(Timestamp{Time: ts.Time, diskWholeSecond: true})
	}
	switch v.Kind() {
	case reflect.Interface:
		if v.IsNil() {
			return v
		}
		inner := cloneForDisk(v.Elem())
		out := reflect.New(v.Type()).Elem()
		out.Set(inner)
		return out
	case reflect.Ptr:
		if v.IsNil() {
			return v
		}
		out := reflect.New(v.Type().Elem())
		out.Elem().Set(cloneForDisk(v.Elem()))
		return out
	case reflect.Struct:
		out := reflect.New(v.Type()).Elem()
		out.Set(v)
		for i := 0; i < v.NumField(); i++ {
			if out.Field(i).CanSet() {
				out.Field(i).Set(cloneForDisk(v.Field(i)))
			}
		}
		return out
	case reflect.Slice:
		if v.IsNil() {
			return v
		}
		out := reflect.MakeSlice(v.Type(), v.Len(), v.Len())
		for i := 0; i < v.Len(); i++ {
			out.Index(i).Set(cloneForDisk(v.Index(i)))
		}
		return out
	case reflect.Map:
		if v.IsNil() {
			return v
		}
		out := reflect.MakeMapWithSize(v.Type(), v.Len())
		iter := v.MapRange()
		for iter.Next() {
			out.SetMapIndex(iter.Key(), cloneForDisk(iter.Value()))
		}
		return out
	default:
		return v
	}
}
