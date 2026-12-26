package routing

import (
	"context"
	"fmt"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/hostile"
)

// Router sends task:<project> targets to the tasks tracker and everything else to the issues
// tracker.
type Router struct {
	Issues effect.Tracker
	Tasks  effect.Tracker
}

var _ effect.Tracker = Router{}

func (r Router) File(ctx context.Context, key string, issue effect.Issue) error {
	side, err := r.side(issue.Target)
	if err != nil {
		return err
	}
	return side.File(ctx, key, issue)
}

func (r Router) Ask(ctx context.Context, key string, question effect.Question) error {
	side, err := r.side(question.Target)
	if err != nil {
		return err
	}
	return side.Ask(ctx, key, question)
}

func (r Router) Resolve(ctx context.Context, key string, closing effect.Closing) error {
	side, err := r.side(closing.Target)
	if err != nil {
		return err
	}
	return side.Resolve(ctx, key, closing)
}

func (r Router) side(target hostile.Slug) (effect.Tracker, error) {
	_, isTask, err := FromTarget(target.String())
	switch {
	case err != nil:
		return nil, fmt.Errorf("%s is not a task target: %w", target, err)
	case isTask:
		return r.Tasks, nil
	default:
		return r.Issues, nil
	}
}

// ProjectTargets hands the tracker it wraps the bare project of a task: target, since a skift
// project is `almanac` and not `task:almanac`. It refuses any other target.
type ProjectTargets struct{ Tracker effect.Tracker }

var _ effect.Tracker = ProjectTargets{}

func (p ProjectTargets) File(ctx context.Context, key string, issue effect.Issue) error {
	project, err := bareProject(issue.Target)
	if err != nil {
		return err
	}
	issue.Target = project
	return p.Tracker.File(ctx, key, issue)
}

func (p ProjectTargets) Ask(ctx context.Context, key string, question effect.Question) error {
	project, err := bareProject(question.Target)
	if err != nil {
		return err
	}
	question.Target = project
	return p.Tracker.Ask(ctx, key, question)
}

func (p ProjectTargets) Resolve(ctx context.Context, key string, closing effect.Closing) error {
	project, err := bareProject(closing.Target)
	if err != nil {
		return err
	}
	closing.Target = project
	return p.Tracker.Resolve(ctx, key, closing)
}

func bareProject(target hostile.Slug) (hostile.Slug, error) {
	var none hostile.Slug
	project, isTask, err := FromTarget(target.String())
	switch {
	case err != nil:
		return none, fmt.Errorf("%s is not a task target: %w", target, err)
	case !isTask:
		return none, fmt.Errorf("%s is not a task target: no task: prefix", target)
	}
	return hostile.ParseSlug(project.String())
}
