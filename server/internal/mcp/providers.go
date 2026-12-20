package mcp

// ProviderRegistry 能力提供者注册与选择层：生成类与搜索类各持有一个当前启用的 provider。
// 新增生图/生视频/搜索服务时只需实现对应接口并在引擎构建工具箱时注册，不改工具定义与上层调用。
type ProviderRegistry struct {
	generation GenerationProvider
	search     SearchProvider
}

// NewProviderRegistry 创建空的能力提供者注册表。
func NewProviderRegistry() *ProviderRegistry {
	return &ProviderRegistry{}
}

// RegisterGeneration 注册当前启用的生成类 provider。
func (r *ProviderRegistry) RegisterGeneration(provider GenerationProvider) {
	if r == nil {
		return
	}
	r.generation = provider
}

// RegisterSearch 注册当前启用的搜索类 provider。
func (r *ProviderRegistry) RegisterSearch(provider SearchProvider) {
	if r == nil {
		return
	}
	r.search = provider
}

// Generation 返回当前启用的生成类 provider（未注册时为 nil）。
func (r *ProviderRegistry) Generation() GenerationProvider {
	if r == nil {
		return nil
	}
	return r.generation
}

// Search 返回当前启用的搜索类 provider（未注册时为 nil）。
func (r *ProviderRegistry) Search() SearchProvider {
	if r == nil {
		return nil
	}
	return r.search
}
