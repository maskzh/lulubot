package schedule

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

// 标准 5 段 Cron 解析与搜索边界常量。
const (
	// cronExpectedFieldCount 标准 5 段 Cron 固定字段数（分 时 日 月 周）。
	cronExpectedFieldCount = 5
	// cronMaxSearchYears 向前搜索下次触发时间的最大年数（覆盖 2 月 29 日跨世纪闰年间隔）。
	cronMaxSearchYears = 8
	// cronSundayAliasValue 星期日允许写 7（自动归一化为 0）。
	cronSundayAliasValue = 7
	// cronMinMinute 分钟字段最小值。
	cronMinMinute = 0
	// cronMaxMinute 分钟字段最大值。
	cronMaxMinute = 59
	// cronMinHour 小时字段最小值。
	cronMinHour = 0
	// cronMaxHour 小时字段最大值。
	cronMaxHour = 23
	// cronMinDayOfMonth 日期字段最小值。
	cronMinDayOfMonth = 1
	// cronMaxDayOfMonth 日期字段最大值。
	cronMaxDayOfMonth = 31
	// cronMinMonth 月份字段最小值。
	cronMinMonth = 1
	// cronMaxMonth 月份字段最大值。
	cronMaxMonth = 12
	// cronMinDayOfWeek 星期字段最小值（0 = 周日）。
	cronMinDayOfWeek = 0
)

// cronParseError 标准 5 段 Cron 表达式解析错误。
type cronParseError struct {
	Field       string
	Raw         string
	Reason      string
	ActualCount int
}

// Error 返回与 Swift CronExpression.ParseError 对齐的中文错误信息。
func (e *cronParseError) Error() string {
	if e.Field == "" {
		return fmt.Sprintf("Cron 表达式必须包含 %d 段（分 时 日 月 周），当前为 %d 段", cronExpectedFieldCount, e.ActualCount)
	}
	return fmt.Sprintf("Cron 字段「%s」无效（%s）：%s", e.Field, e.Raw, e.Reason)
}

// cronExpression 已解析的标准 5 段 Cron 表达式（分 时 日 月 周）。
type cronExpression struct {
	RawValue             string
	Minutes              map[int]struct{}
	Hours                map[int]struct{}
	DaysOfMonth          map[int]struct{}
	Months               map[int]struct{}
	DaysOfWeek           map[int]struct{}
	IsDayOfMonthWildcard bool
	IsDayOfWeekWildcard  bool
}

// String 返回规范化后的 5 段 Cron 表达式字符串。
func (c *cronExpression) String() string {
	return c.RawValue
}

// parseCron 解析标准 5 段 Cron 表达式（支持 *、范围 a-b、步进 */n 与 a-b/n、列表 a,b 及星期 0/7 兼容）。
func parseCron(expression string) (*cronExpression, error) {
	fields := strings.Fields(strings.TrimSpace(expression))
	if len(fields) != cronExpectedFieldCount {
		return nil, &cronParseError{ActualCount: len(fields)}
	}

	minutes, err := parseCronField(fields[0], "分", cronMinMinute, cronMaxMinute)
	if err != nil {
		return nil, err
	}
	hours, err := parseCronField(fields[1], "时", cronMinHour, cronMaxHour)
	if err != nil {
		return nil, err
	}
	dom, err := parseCronField(fields[2], "日", cronMinDayOfMonth, cronMaxDayOfMonth)
	if err != nil {
		return nil, err
	}
	months, err := parseCronField(fields[3], "月", cronMinMonth, cronMaxMonth)
	if err != nil {
		return nil, err
	}
	rawDOW, err := parseCronField(fields[4], "周", cronMinDayOfWeek, cronSundayAliasValue)
	if err != nil {
		return nil, err
	}
	dow := make(map[int]struct{}, len(rawDOW))
	for v := range rawDOW {
		if v == cronSundayAliasValue {
			dow[0] = struct{}{}
		} else {
			dow[v] = struct{}{}
		}
	}

	return &cronExpression{
		RawValue:             strings.Join(fields, " "),
		Minutes:              minutes,
		Hours:                hours,
		DaysOfMonth:          dom,
		Months:               months,
		DaysOfWeek:           dow,
		IsDayOfMonthWildcard: fields[2] == "*",
		IsDayOfWeekWildcard:  fields[4] == "*",
	}, nil
}

// NextFireTime 计算指定时区下严格晚于 after 的下一次触发时间（精确到整分钟，秒归零）。
func (c *cronExpression) NextFireTime(after time.Time, loc *time.Location) (time.Time, bool) {
	if loc == nil {
		loc = time.Local
	}
	base := after.In(loc)
	// 从 after 的精确绝对时刻推进到下一整分钟（避免夏令时回拨重叠小时内 time.Date 倒退 1 小时）
	candidate := base.Add(-time.Duration(base.Second())*time.Second - time.Duration(base.Nanosecond()) + time.Minute)
	maxYear := candidate.Year() + cronMaxSearchYears

	for {
		year := candidate.Year()
		if year > maxYear {
			return time.Time{}, false
		}
		month := int(candidate.Month())
		day := candidate.Day()
		hour := candidate.Hour()
		minute := candidate.Minute()

		// 1. 匹配月份
		if _, ok := c.Months[month]; !ok {
			candidate = time.Date(year, time.Month(month+1), 1, 0, 0, 0, 0, loc)
			continue
		}

		// 2. 匹配日期（Vixie Cron 语义：日与周均非通配时取并集，否则取交集）
		if !c.matchesDay(day, int(candidate.Weekday())) {
			candidate = time.Date(year, time.Month(month), day+1, 0, 0, 0, 0, loc)
			continue
		}

		// 3. 匹配小时
		if _, ok := c.Hours[hour]; !ok {
			nextHour := candidate.Add(time.Hour)
			aligned := time.Date(nextHour.Year(), nextHour.Month(), nextHour.Day(), nextHour.Hour(), 0, 0, 0, loc)
			if aligned.After(candidate) {
				candidate = aligned
			} else {
				candidate = nextHour
			}
			continue
		}

		// 4. 匹配分钟
		if _, ok := c.Minutes[minute]; !ok {
			candidate = candidate.Add(time.Minute)
			continue
		}

		return candidate, true
	}
}

func (c *cronExpression) matchesDay(dayOfMonth, dayOfWeek int) bool {
	_, domMatch := c.DaysOfMonth[dayOfMonth]
	_, dowMatch := c.DaysOfWeek[dayOfWeek]
	if !c.IsDayOfMonthWildcard && !c.IsDayOfWeekWildcard {
		return domMatch || dowMatch
	}
	return domMatch && dowMatch
}

func parseCronField(raw, name string, minVal, maxVal int) (map[int]struct{}, error) {
	if raw == "" {
		return nil, &cronParseError{Field: name, Raw: raw, Reason: "字段不能为空"}
	}
	parts := strings.Split(raw, ",")
	values := make(map[int]struct{})

	for _, part := range parts {
		if part == "" {
			return nil, &cronParseError{Field: name, Raw: raw, Reason: "包含空列表项"}
		}
		stepParts := strings.Split(part, "/")
		if len(stepParts) > 2 {
			return nil, &cronParseError{Field: name, Raw: raw, Reason: "步长格式错误"}
		}

		base := stepParts[0]
		step := 1
		if len(stepParts) == 2 {
			parsedStep, err := strconv.Atoi(stepParts[1])
			if err != nil || parsedStep <= 0 {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: "步长必须是正整数"}
			}
			step = parsedStep
		}

		var start, end int
		switch {
		case base == "*":
			start, end = minVal, maxVal
		case strings.Contains(base, "-"):
			bounds := strings.Split(base, "-")
			if len(bounds) != 2 {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: "范围格式错误"}
			}
			s, err1 := strconv.Atoi(bounds[0])
			e, err2 := strconv.Atoi(bounds[1])
			if err1 != nil || err2 != nil {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: "范围格式错误"}
			}
			if s < minVal || s > maxVal || e < minVal || e > maxVal {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: fmt.Sprintf("数值超出允许范围 %d-%d", minVal, maxVal)}
			}
			if s > e {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: "范围起点不能大于终点"}
			}
			start, end = s, e
		default:
			single, err := strconv.Atoi(base)
			if err != nil {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: "不是有效整数"}
			}
			if single < minVal || single > maxVal {
				return nil, &cronParseError{Field: name, Raw: raw, Reason: fmt.Sprintf("数值超出允许范围 %d-%d", minVal, maxVal)}
			}
			start = single
			if len(stepParts) == 2 {
				end = maxVal
			} else {
				end = single
			}
		}

		for cur := start; cur <= end; cur += step {
			values[cur] = struct{}{}
		}
	}

	if len(values) == 0 {
		return nil, &cronParseError{Field: name, Raw: raw, Reason: "未匹配任何有效值"}
	}
	return values, nil
}
