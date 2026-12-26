package routing_test

import (
	"context"
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/hostile"

	"github.com/technicalpickles/brined-almanac/routing"
)

type recorder struct {
	calls     []string
	questions []effect.Question
}

func (r *recorder) File(_ context.Context, key string, issue effect.Issue) error {
	r.calls = append(r.calls, "file "+key+" "+issue.Target.String())
	return nil
}

func (r *recorder) Ask(_ context.Context, key string, q effect.Question) error {
	r.calls = append(r.calls, "ask "+key+" "+q.Target.String())
	r.questions = append(r.questions, q)
	return nil
}

func (r *recorder) Resolve(_ context.Context, key string, c effect.Closing) error {
	r.calls = append(r.calls, "resolve "+key+" "+c.Target.String())
	return nil
}

func route(t *testing.T, target string, ask bool) (issues, tasks *recorder, err error) {
	t.Helper()
	issues, tasks = &recorder{}, &recorder{}
	r := routing.Router{Issues: issues, Tasks: tasks}
	slug := hostile.MustParseSlug(target)
	if ask {
		err = r.Ask(context.Background(), "k", effect.Question{Question: "q", Target: slug, Body: hostile.New("b")})
	} else {
		err = r.File(context.Background(), "k", effect.Issue{Title: "t", Target: slug, Body: hostile.New("b")})
	}
	return issues, tasks, err
}

func TestATaskTargetGoesToTheTasksSide(t *testing.T) {
	for _, ask := range []bool{false, true} {
		issues, tasks, err := route(t, "task:homelab.backup", ask)
		if err != nil || len(issues.calls) != 0 || len(tasks.calls) != 1 {
			t.Errorf("ask=%v: err %v, issues %v, tasks %v", ask, err, issues.calls, tasks.calls)
		}
	}
}

func TestARepositoryTargetGoesToTheIssuesSide(t *testing.T) {
	for _, ask := range []bool{false, true} {
		issues, tasks, err := route(t, "technicalpickles/brineworks", ask)
		if err != nil || len(issues.calls) != 1 || len(tasks.calls) != 0 {
			t.Errorf("ask=%v: err %v, issues %v, tasks %v", ask, err, issues.calls, tasks.calls)
		}
	}
}

func TestAQuestionIsAskedWholeAndNotFiled(t *testing.T) {
	for _, target := range []string{"task:homelab.backup", "technicalpickles/brineworks"} {
		issues, tasks := &recorder{}, &recorder{}
		question := effect.Question{Question: "q", Target: hostile.MustParseSlug(target), Pull: 42, Body: hostile.New("b")}
		if err := (routing.Router{Issues: issues, Tasks: tasks}).Ask(context.Background(), "k", question); err != nil {
			t.Fatal(err)
		}
		calls := slices.Concat(issues.calls, tasks.calls)
		asked := slices.Concat(issues.questions, tasks.questions)
		if !slices.Equal(calls, []string{"ask k " + target}) || !reflect.DeepEqual(asked, []effect.Question{question}) {
			t.Errorf("%s: calls %v, asked %v", target, calls, asked)
		}
	}
}

func TestResolveGoesToTheSideThatFiled(t *testing.T) {
	for target, wantTasks := range map[string]bool{"task:homelab.backup": true, "technicalpickles/brineworks": false} {
		issues, tasks := &recorder{}, &recorder{}
		closing := effect.Closing{Target: hostile.MustParseSlug(target)}
		if err := (routing.Router{Issues: issues, Tasks: tasks}).Resolve(context.Background(), "k", closing); err != nil {
			t.Fatal(err)
		}
		if (len(tasks.calls) == 1) != wantTasks || len(issues.calls)+len(tasks.calls) != 1 {
			t.Errorf("%s: issues %v, tasks %v", target, issues.calls, tasks.calls)
		}
	}
}

func TestATaskTargetWithABadProjectGoesNowhere(t *testing.T) {
	for _, ask := range []bool{false, true} {
		issues, tasks, err := route(t, "task:Bad", ask)
		if err == nil || !strings.Contains(err.Error(), "task:Bad is not a task target") {
			t.Errorf("ask=%v: got %v", ask, err)
		}
		if len(issues.calls)+len(tasks.calls) != 0 {
			t.Errorf("ask=%v: something was filed: %v %v", ask, issues.calls, tasks.calls)
		}
	}
}

func TestAProjectTargetsTrackerHandsOnTheBareProject(t *testing.T) {
	inner := &recorder{}
	tasks := routing.ProjectTargets{Tracker: inner}
	ctx, target := context.Background(), hostile.MustParseSlug("task:picklehome")
	err := errors.Join(
		tasks.File(ctx, "k1", effect.Issue{Target: target}),
		tasks.Ask(ctx, "k2", effect.Question{Target: target}),
		tasks.Resolve(ctx, "k3", effect.Closing{Target: target}),
	)
	want := []string{"file k1 picklehome", "ask k2 picklehome", "resolve k3 picklehome"}
	if err != nil || !slices.Equal(inner.calls, want) {
		t.Fatal(err, inner.calls)
	}
}

func TestAProjectTargetsQuestionKeepsItsPullNumber(t *testing.T) {
	inner := &recorder{}
	question := effect.Question{Question: "q", Target: hostile.MustParseSlug("task:picklehome"), Pull: 42, Body: hostile.New("b")}
	if err := (routing.ProjectTargets{Tracker: inner}).Ask(context.Background(), "k", question); err != nil {
		t.Fatal(err)
	}
	question.Target = hostile.MustParseSlug("picklehome")
	if !reflect.DeepEqual(inner.questions, []effect.Question{question}) {
		t.Fatal(inner.questions)
	}
}

func TestATargetWithoutTheTaskPrefixIsRefusedBeforeTheTrackerSeesIt(t *testing.T) {
	inner := &recorder{}
	err := routing.ProjectTargets{Tracker: inner}.File(context.Background(), "k", effect.Issue{Target: hostile.MustParseSlug("technicalpickles/brineworks")})
	if err == nil || !strings.Contains(err.Error(), "not a task target") || len(inner.calls) != 0 {
		t.Fatal(err, inner.calls)
	}
}
