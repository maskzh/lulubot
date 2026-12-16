package schedule

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/robfig/cron/v3"
)

// 标准 5 段 Cron 解析常量。
const (
	// cronExpectedFieldCount 标准 5 段 Cron 固定字段数（分 时 日 月 周）。
	cronExpectedFieldCount = 5
	// cronSundayAliasValue 星期日兼容写法 7（在交给 robfig/cron 解析前归一化为 0）。
	cronSundayAliasValue = 7
)

// standardCronParser 严格标准 5 段 Cron 解析器（分 时 日 月 周，不启用 @descriptor）。
var standardCronParser = cron.NewParser(cron.Minute | cron.Hour | cron.Dom | cron.Month | cron.Dow)

// cronParseError 标准 5 段 Cron 表达式解析错误。
type cronParseError struct {
	Raw         string
	Reason      string
	ActualCount int
}

// Error 返回面向用户的中文 Cron 解析错误说明。
func (e *cronParseError) Error() string {
	if e.ActualCount != 0 || e.Reason == "" {
		return fmt.Sprintf("Cron 表达式必须包含 %d 段（分 时 日 月 周），当前为 %d 段", cronExpectedFieldCount, e.ActualCount)
	}
	return fmt.Sprintf("Cron 表达式无效（%s）：%s", e.Raw, e.Reason)
}

// cronExpression 已解析的标准 5 段 Cron 表达式（底层委托 robfig/cron/v3 计算）。
type cronExpression struct {
	RawValue string
	spec     *cron.SpecSchedule
}

// parseCron 解析标准 5 段 Cron 表达式（支持 *、范围 a-b、步进 */n 与 a-b/n、列表 a,b 及星期 0/7 兼容）。
func parseCron(expression string) (*cronExpression, error) {
	trimmed := strings.TrimSpace(expression)
	if strings.HasPrefix(trimmed, "TZ=") || strings.HasPrefix(trimmed, "CRON_TZ=") || strings.HasPrefix(trimmed, "@") {
		return nil, &cronParseError{Raw: trimmed, Reason: "仅支持标准 5 段数字 Cron 表达式"}
	}
	fields := strings.Fields(trimmed)
	if len(fields) != cronExpectedFieldCount {
		return nil, &cronParseError{Raw: trimmed, ActualCount: len(fields)}
	}
	// 严格校验各段不含英文缩写、问号等扩展语法（与既有规则对齐），并处理星期 7 -> 0 兼容。
	normalizedFields := make([]string, cronExpectedFieldCount)
	copy(normalizedFields, fields)
	dowField, err := normalizeSundayAlias(fields[4])
	if err != nil {
		return nil, &cronParseError{Raw: trimmed, Reason: err.Error()}
	}
	normalizedFields[4] = dowField
	for _, f := range normalizedFields {
		if strings.ContainsAny(f, "?#LW") || hasASCIIAlpha(f) ||
			strings.Contains(f, ",,") || strings.HasPrefix(f, ",") || strings.HasSuffix(f, ",") {
			return nil, &cronParseError{Raw: trimmed, Reason: fmt.Sprintf("包含不支持的字段语法 %q", f)}
		}
	}

	parsed, err := standardCronParser.Parse(strings.Join(normalizedFields, " "))
	if err != nil {
		return nil, &cronParseError{Raw: trimmed, Reason: err.Error()}
	}
	spec, ok := parsed.(*cron.SpecSchedule)
	if !ok {
		return nil, &cronParseError{Raw: trimmed, Reason: "无法构造 Cron 调度表"}
	}
	return &cronExpression{
		RawValue: strings.Join(fields, " "),
		spec:     spec,
	}, nil
}

// NextFireTime 计算指定时区下严格晚于 after 的下一次触发时间（精确到整分钟，秒归零）。
func (c *cronExpression) NextFireTime(after time.Time, loc *time.Location) (time.Time, bool) {
	if loc == nil {
		loc = time.Local
	}
	// 构造一份绑定目标时区的副本供 robfig/cron 推进，避免并发修改共享 SpecSchedule。
	s := *c.spec
	s.Location = loc
	next := s.Next(after.In(loc))
	if next.IsZero() {
		return time.Time{}, false
	}
	return next.In(loc), true
}

// normalizeSundayAlias 将星期字段中的 7 及数字起点步长归一化为 robfig/cron 兼容形式：
// "7" -> "0"，"5-7" -> "5-6,0"，"1/2" 按旧版规则展开 1..7 步进为 "1,3,5,0"，"7/1" -> "0"。
func normalizeSundayAlias(raw string) (string, error) {
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, part := range parts {
		if part == "" {
			return "", fmt.Errorf("星期字段包含空列表项")
		}
		stepParts := strings.Split(part, "/")
		if len(stepParts) > 2 {
			return "", fmt.Errorf("星期字段步长格式错误")
		}
		hasStep := len(stepParts) == 2
		step := 1
		if hasStep {
			v, err := strconv.Atoi(stepParts[1])
			if err != nil || v <= 0 {
				return "", fmt.Errorf("星期字段步长必须为正整数")
			}
			step = v
		}
		base := stepParts[0]
		switch {
		case base == "*":
			out = append(out, part)
		case strings.Contains(base, "-"):
			if !strings.Contains(base, "7") {
				out = append(out, part)
				continue
			}
			bounds := strings.Split(base, "-")
			if len(bounds) != 2 {
				return "", fmt.Errorf("星期字段范围格式错误")
			}
			start, err1 := strconv.Atoi(bounds[0])
			end, err2 := strconv.Atoi(bounds[1])
			if err1 != nil || err2 != nil || start < 0 || end > cronSundayAliasValue || start > end {
				return "", fmt.Errorf("星期字段范围超出 0-7")
			}
			out = append(out, expandWeekdayStep(start, end, step)...)
		case hasStep:
			start, err := strconv.Atoi(base)
			if err != nil || start < 0 || start > cronSundayAliasValue {
				return "", fmt.Errorf("星期字段步长起点超出 0-7")
			}
			out = append(out, expandWeekdayStep(start, cronSundayAliasValue, step)...)
		case base == "7":
			out = append(out, "0")
		default:
			out = append(out, part)
		}
	}
	return strings.Join(out, ","), nil
}

func expandWeekdayStep(start, end, step int) []string {
	seen := make(map[int]struct{})
	values := make([]string, 0, (end-start)/step+1)
	for cur := start; cur <= end; cur += step {
		mapped := cur
		if mapped == cronSundayAliasValue {
			mapped = 0
		}
		if _, dup := seen[mapped]; dup {
			continue
		}
		seen[mapped] = struct{}{}
		values = append(values, strconv.Itoa(mapped))
	}
	return values
}

func hasASCIIAlpha(s string) bool {
	for i := 0; i < len(s); i++ {
		if (s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') {
			return true
		}
	}
	return false
}
