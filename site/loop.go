// Package site builds the website from loop.toml and the templates beside it.
package site

import (
	"errors"
	"fmt"
	"time"

	"github.com/BurntSushi/toml"
)

// Actor is who took a step.
type Actor string

// The actors a step can name.
const (
	Code  Actor = "code"
	Model Actor = "model"
	Me    Actor = "me"
)

// UnmarshalText reads an actor and refuses any other.
func (a *Actor) UnmarshalText(text []byte) error {
	switch v := Actor(text); v {
	case Code, Model, Me:
		*a = v
		return nil
	}
	return fmt.Errorf("unknown actor %q", text)
}

// State is how much of a piece is switched on.
type State string

// The states a piece can be in.
const (
	Running  State = "running"
	BuiltOff State = "built, off"
	Planned  State = "planned"
)

// UnmarshalText reads a state and refuses any other.
func (s *State) UnmarshalText(text []byte) error {
	switch v := State(text); v {
	case Running, BuiltOff, Planned:
		*s = v
		return nil
	}
	return fmt.Errorf("unknown state %q", text)
}

// Lap is one trip around the loop. Holding its steps means a step can't name a wrong lap.
type Lap struct {
	Title string `toml:"title"`
	Steps []Step `toml:"step"`
}

// Step is one thing that happened.
type Step struct {
	Date time.Time `toml:"date"`
	Who  Actor     `toml:"who"`
	What string    `toml:"what"`
	Left string    `toml:"left"` // what the step left behind
}

// Piece is one part of the factory and whether it runs.
type Piece struct {
	Name    string    `toml:"name"`
	State   State     `toml:"state"`
	Checked time.Time `toml:"checked"`
	Basis   string    `toml:"basis"`
	Doc     string    `toml:"doc"` // optional repository path, may end in #anchor
}

// Loop is what the loop page shows.
type Loop struct {
	Laps   []Lap   `toml:"lap"`
	Pieces []Piece `toml:"piece"`
}

// Parse decodes and checks the data. today is the latest date a check may carry.
func Parse(text string, today time.Time) (*Loop, error) {
	var loop Loop
	md, err := toml.Decode(text, &loop)
	if err != nil {
		return nil, err
	}
	if un := md.Undecoded(); len(un) > 0 {
		return nil, fmt.Errorf("unknown key %s", un[0])
	}
	if err := loop.check(today); err != nil {
		return nil, err
	}
	return &loop, nil
}

// day is a date as text. The TOML library reads a bare date as local midnight, so dates are
// compared this way and never as instants.
func day(t time.Time) string { return t.Format("2006-01-02") }

func (l *Loop) check(today time.Time) error {
	if len(l.Laps) == 0 {
		return errors.New("no laps")
	}
	if len(l.Pieces) == 0 {
		return errors.New("no pieces")
	}
	above := ""
	for i, lap := range l.Laps {
		if lap.Title == "" {
			return fmt.Errorf("lap %d: no title", i+1)
		}
		if len(lap.Steps) == 0 {
			return fmt.Errorf("lap %d: no steps", i+1)
		}
		for j, s := range lap.Steps {
			at := fmt.Sprintf("lap %d, step %d", i+1, j+1)
			switch {
			case s.Date.IsZero():
				return fmt.Errorf("%s: no date", at)
			case s.Who == "":
				return fmt.Errorf("%s: no who", at)
			case s.What == "":
				return fmt.Errorf("%s: no what", at)
			case s.Left == "":
				return fmt.Errorf("%s: no left", at)
			case day(s.Date) < above:
				return fmt.Errorf("%s: dated before the step above it", at)
			}
			above = day(s.Date)
		}
	}
	for i, p := range l.Pieces {
		at := fmt.Sprintf("piece %d", i+1)
		switch {
		case p.Name == "":
			return fmt.Errorf("%s: no name", at)
		case p.State == "":
			return fmt.Errorf("%s: no state", at)
		case p.Checked.IsZero():
			return fmt.Errorf("%s: no checked date", at)
		case day(p.Checked) > day(today):
			return fmt.Errorf("%s: checked in the future", at)
		case p.Basis == "":
			return fmt.Errorf("%s: no basis", at)
		}
	}
	return nil
}
