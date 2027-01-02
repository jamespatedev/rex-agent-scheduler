package main

// The block type the plugin offers, as it appears in block_creator.list.

const (
	creatorName = "com.github.jamespatedev.agents"
	category    = "Scheduled Agents"
)

func creator() map[string]any {
	obj := map[string]any{"type": "object"}
	nameArg := map[string]any{"type": "object", "properties": map[string]any{
		"name": map[string]any{"type": "string", "description": "The agent. Left out: the selected one."},
	}, "additionalProperties": false}
	note := map[string]any{"type": "object", "properties": map[string]any{
		"note": map[string]any{"type": "string", "description": "What happened, as the panel shows it."},
	}}
	stateOut := map[string]any{"type": "object", "properties": map[string]any{
		"selected": map[string]any{"type": "string"},
		"view":     map[string]any{"type": "string"},
		"note":     map[string]any{"type": "string"},
		"agents":   map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
	}}
	// A method's one action, named after the method. Rex ignores a lone "action" since API revision 72: it only reads
	// the "actions" list, and "keys" refer to the names in it.
	actions := func(name, title, description string) []map[string]any {
		return []map[string]any{{"name": name, "title": title, "category": category, "description": description}}
	}
	onAgent := func(name, description, title, actionDescription string) map[string]any {
		return map[string]any{"description": description, "input_schema": nameArg, "output_schema": note,
			"actions": actions(name, title, actionDescription)}
	}
	viewArg := map[string]any{"type": "object", "properties": map[string]any{
		"view": map[string]any{"type": "string", "enum": []string{"details", "history", "next"}},
	}, "required": []string{"view"}, "additionalProperties": false}

	return map[string]any{
		"name":        creatorName,
		"title":       "Scheduled Agents",
		"description": "The status of the agents that rex-agent-scheduler runs, with keys to act on them.",
		"flavors": []map[string]any{{
			"name": "panel", "title": "Scheduled Agents Panel", "ui": []string{"terminal"},
			"description": "Every agent's next run, state and last result, redrawn every few seconds.",
		}},
		"api": map[string]any{
			"methods": map[string]any{
				"state": map[string]any{"description": "The panel's selected agent, view, note and agents.",
					"input_schema": obj, "output_schema": stateOut},
				"refresh": map[string]any{"description": "Redraw the panel now.", "input_schema": obj,
					"output_schema": stateOut, "actions": actions("refresh", "Refresh the Panel", "Redraw the status panel now")},
				"select": map[string]any{"description": "Select an agent by name.", "output_schema": stateOut,
					"input_schema": map[string]any{"type": "object", "properties": map[string]any{
						"name": map[string]any{"type": "string"}}, "required": []string{"name"},
						"additionalProperties": false}},
				"view": map[string]any{"description": "Show the selected agent's details, history or next runs.",
					"input_schema": viewArg, "output_schema": stateOut,
					"actions": []map[string]any{
						{"name": "details", "title": "Show Agent Details", "category": category, "args": map[string]any{"view": "details"}},
						{"name": "history", "title": "Show Agent History", "category": category, "args": map[string]any{"view": "history"}},
						{"name": "next", "title": "Show Upcoming Runs", "category": category, "args": map[string]any{"view": "next"}},
					}},
				"run_now": onAgent("run_now", "Start a run of the agent now.", "Run Agent Now",
					"Start a run of the selected agent now"),
				"toggle_pause": onAgent("toggle_pause", "Pause the agent's scheduled runs, or resume them.", "Pause or Resume Agent",
					"Pause the selected agent, or resume it"),
				"show_tab": onAgent("show_tab", "Switch to the tab of the agent's latest run.", "Show Agent's Tab",
					"Switch to the selected agent's latest run"),
				"open_screen": onAgent("open_screen", "Open the last run's saved screen in a pager, in a new tab.",
					"Show Last Run's Screen", "Read the selected agent's last saved screen"),
				"edit": onAgent("edit", "Open the agent's file in $VISUAL or $EDITOR, in a new tab.", "Edit Agent",
					"Edit the selected agent's file"),
			},
			"keys": []map[string]any{
				{"key": "enter", "action": "show_tab", "title": "Show Agent's Tab"},
				{"key": "r", "action": "run_now", "title": "Run Now"},
				{"key": "p", "action": "toggle_pause", "title": "Pause or Resume"},
				{"key": "h", "action": "history", "title": "History"},
				{"key": "n", "action": "next", "title": "Upcoming Runs"},
				{"key": "v", "action": "open_screen", "title": "Last Screen"},
				{"key": "e", "action": "edit", "title": "Edit"},
			},
		},
	}
}
