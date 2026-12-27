package legacyjson

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

const (
	// ProjectsDirName 项目数据子目录名。
	ProjectsDirName = "projects"
	// ProjectDocsDirName 无外部目录时存放项目文档的子目录名。
	ProjectDocsDirName = "docs"
	// ProjectFilesDirName 项目共享产物目录名（严禁写入状态或进度文件）。
	ProjectFilesDirName = "files"
)

func ValidateProjectID(projectID string) error {
	if projectID == "" || projectID == "." || projectID == ".." || !isSafeBoardName(projectID) {
		return fmt.Errorf("%w: %q", ErrInvalidBoardRootTaskID, projectID)
	}
	return nil
}

func readProjectsStrictUnlocked(path string) ([]protocol.Project, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []protocol.Project{}, nil
		}
		return nil, err
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return nil, fmt.Errorf("项目索引损坏：%s 为空文件", path)
	}
	var projects []protocol.Project
	if err := json.Unmarshal(data, &projects); err != nil {
		return nil, fmt.Errorf("项目索引损坏：%w", err)
	}
	if projects == nil {
		return nil, fmt.Errorf("项目索引损坏：%s 不是项目数组", path)
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return projects, nil
}

func (s *FileStore) LoadProjects() ([]protocol.Project, error) {
	var result []protocol.Project
	err := s.withLock(func() error {
		projects, err := readProjectsStrictUnlocked(s.projectsFile)
		if err != nil {
			return err
		}
		result = projects
		return nil
	})
	return result, err
}

func (s *FileStore) SaveProjects(projects []protocol.Project) error {
	if projects == nil {
		projects = []protocol.Project{}
	}
	for i := range projects {
		projects[i].Normalize()
	}
	return s.withLock(func() error {
		if fileExists(s.projectsFile) {
			if _, err := readProjectsStrictUnlocked(s.projectsFile); err != nil {
				return err
			}
		}
		return writeJSONAtomic(s.projectsFile, projects, false)
	})
}

func (s *FileStore) UpsertProject(project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	project.Normalize()
	return s.withLock(func() error {
		projects, err := readProjectsStrictUnlocked(s.projectsFile)
		if err != nil {
			return err
		}
		found := false
		for i := range projects {
			if projects[i].ID == project.ID {
				projects[i] = project
				found = true
				break
			}
		}
		if !found {
			projects = append(projects, project)
		}
		return writeJSONAtomic(s.projectsFile, projects, false)
	})
}

func (s *FileStore) ProjectDir(projectID string) string {
	if ValidateProjectID(projectID) != nil {
		return ""
	}
	return filepath.Join(s.projectsDir, projectID)
}

func (s *FileStore) ProjectDocsDir(projectID string) string {
	if dir := s.ProjectDir(projectID); dir != "" {
		return filepath.Join(dir, ProjectDocsDirName)
	}
	return ""
}

func (s *FileStore) ProjectFilesDir(projectID string) string {
	if dir := s.ProjectDir(projectID); dir != "" {
		return filepath.Join(dir, ProjectFilesDirName)
	}
	return ""
}

func (s *FileStore) ProjectBoardPath(projectID string) string { return s.BoardFilePath(projectID) }

func (s *FileStore) EnsureProjectDirs(project protocol.Project) error {
	if err := ValidateProjectID(project.ID); err != nil {
		return err
	}
	for _, dir := range []string{s.ProjectDir(project.ID), s.ProjectDocsDir(project.ID), s.ProjectFilesDir(project.ID)} {
		if err := os.MkdirAll(dir, dirPerm); err != nil {
			return err
		}
	}
	return nil
}
