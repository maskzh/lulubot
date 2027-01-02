package mcp

import (
	"sort"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// guardToolboxSchema 全量工具 schema 快照（工具名｜参数名排序｜required 排序），用于守卫本次术语改动未触碰协议结构。
const guardToolboxSchema = `artifact_delete|id|id
artifact_generation_wait|id|id
artifact_image_generate|background,complexity,model,n,prompt,quality,reference_images,resolution,size|prompt
artifact_list|bot_only|
artifact_publish|description,files,html,id,source_dir,title|title
artifact_read|file,id,version|id
artifact_video_generate|image,model,prompt,reference_images,seconds,size|prompt
board_post|text|text
board_snapshot||
bot_create|agent,instructions,name,persona,project,summary,template_bot|name
bot_delete|bot,purge_data|bot
bot_list||
bot_memory_delete|id|id
bot_memory_list|limit,namespace|
bot_memory_save|content,namespace,tags,title|content,title
bot_memory_search|limit,namespace,query|query
bot_memory_update|content,id,tags,title|id
bot_message_cancel|reason,task_id|task_id
bot_message_send|bot,message,task_id,thread|bot,message
bot_profile_update|avatar,instructions,name,summary|
bot_update|bot,instructions,new_name,summary|bot
calendar_events_create|all_day,calendar,end_date,location,notes,start_date,title|start_date,title
calendar_events_list|calendar,end_date,start_date|
clipboard_read||
clipboard_write|text|text
notes_create|body,folder,title|body,title
notes_search|folder,limit,query|
post|label,task_id,text|text
project_archive|confirm,project|project
project_create|dir,lead,name|name
project_invite_member|bot,project|bot,project
project_list||
project_remove_member|bot,project|bot,project
project_update|dir,instructions,lead,name,project|project
reminders_complete|id,title|
reminders_create|due_date,list,notes,priority,title|title
reminders_list|include_completed,list,query|
render|components,data,mode,surface_id,task_id,title|components
reply|close,task_id,text,title|task_id,text
schedule_create|bot,cron,delay_seconds,delivery_thread,fire_at,max_runs,name,prompt,session_mode,session_rotate_runs|name,prompt
schedule_delete|id|id
schedule_list|id,include_disabled,include_prompt|
schedule_update|cron,delivery_thread,enabled,fire_at,id,max_runs,name,prompt,session_rotate_runs|id
shortcuts_list||
shortcuts_run|input,name|name
subagent_interrupt|id|id
subagent_list|include_finished|
subagent_models|agent|agent
subagent_read|id,lines|id
subagent_send|force,id,message|id,message
subagent_start|agent,async,cwd,effort,model,name,task,task_id|cwd,task
subagent_stop|id|id
subagent_wait|id,mode,tail_lines,timeout_seconds|
system_open|target|target
web_fetch|max_chars,offset,url|url
web_search|allowed_domains,blocked_domains,count,images,query,recency_days,search_context_size|query`

// TestGuard_ToolboxTerminologyAndSchema 守卫全部 MCP 工具描述不含旧术语「话题」，且工具名、参数名与 required 不变。
func TestGuard_ToolboxTerminologyAndSchema(t *testing.T) {
	registry := NewProviderRegistry()
	registry.RegisterGeneration(&fakeGenerationProvider{})
	registry.RegisterSearch(&fakeSearchProvider{})
	tb := NewToolbox(ToolboxConfig{
		Caller: protocol.Bot{
			ID:              "bot-guard",
			Name:            "Guard",
			AgentID:         "claude-code",
			MemoryNamespace: "bot-guard",
			IsLead:          true,
		},
		ProjectID:     "prj-guard",
		IsProjectLead: true,
		Agents:        []AgentOption{{ID: "claude-code", Name: "Claude Code", IsInstalled: true}},
		Backend:       &stubBackend{},
		Artifacts:     store.NewArtifactStore(t.TempDir()),
		Memory:        &stubMemory{},
		Providers:     registry,
	})

	tools := tb.Tools()
	sort.Slice(tools, func(i, j int) bool { return tools[i].Name < tools[j].Name })
	var schemaLines []string
	for _, tool := range tools {
		if strings.Contains(tool.Description, "话题") {
			t.Errorf("工具 %s 描述仍含旧术语「话题」: %s", tool.Name, tool.Description)
		}
		props := make([]string, 0, len(tool.Properties))
		for name, schema := range tool.Properties {
			props = append(props, name)
			if desc, ok := schema["description"].(string); ok && strings.Contains(desc, "话题") {
				t.Errorf("工具 %s 参数 %s 描述仍含旧术语「话题」: %s", tool.Name, name, desc)
			}
		}
		sort.Strings(props)
		req := append([]string{}, tool.Required...)
		sort.Strings(req)
		schemaLines = append(schemaLines, tool.Name+"|"+strings.Join(props, ",")+"|"+strings.Join(req, ","))
	}
	if got := strings.Join(schemaLines, "\n"); got != guardToolboxSchema {
		t.Fatalf("工具 schema 发生变化（工具名/参数名/required 应保持不变）:\n%s", got)
	}
}
