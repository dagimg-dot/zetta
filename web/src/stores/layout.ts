import { type Accessor, createEffect, createRoot, createSignal } from "solid-js";

/**
 * A panel's width or height the viewer drags, kept in this browser like the theme. It is written to a CSS
 * variable on the root, so the stylesheet keeps doing the layout.
 */
export interface PanelSize {
	/** The size on screen: the one asked for, within what the window allows now. */
	value: Accessor<number>;
	min: number;
	/** The largest it may go now; it follows the window. */
	max: () => number;
	/** The size it takes until the viewer sets one. */
	initial: Accessor<number>;
	set: (px: number) => void;
	reset: () => void;
}

export function clamp(px: number, min: number, max: number): number {
	return Math.round(Math.min(Math.max(px, min), Math.max(min, max)));
}

function createSize(
	key: string,
	cssVar: string,
	initial: Accessor<number>,
	min: number,
	max: () => number,
): PanelSize {
	/** The size the viewer set, or null while the panel keeps its first size. */
	const load = (): number | null => {
		try {
			const n = Number(localStorage.getItem(key));
			return Number.isFinite(n) && n > 0 ? n : null;
		} catch {
			return null;
		}
	};
	const [wanted, setWanted] = createSignal(load());
	const value = () => clamp(wanted() ?? initial(), min, max());
	// Follows the window and, for the inspector, the sidebar; lives as long as the page.
	createRoot(() =>
		createEffect(() =>
			globalThis.document?.documentElement.style.setProperty(cssVar, `${value()}px`),
		),
	);

	const save = (px: number | null) => {
		try {
			if (px === null) localStorage.removeItem(key);
			else localStorage.setItem(key, String(px));
		} catch {
			// Storage can be blocked; the size then lasts for this page only.
		}
	};

	const set = (px: number) => {
		const next = clamp(px, min, max());
		setWanted(next);
		save(next);
	};

	const reset = () => {
		setWanted(null);
		save(null);
	};

	return { value, min, max, initial, set, reset };
}

/** The window's size, or no limit where there is no window, as in tests. */
const windowWidth = () => globalThis.innerWidth ?? Number.POSITIVE_INFINITY;
const windowHeight = () => globalThis.innerHeight ?? Number.POSITIVE_INFINITY;
const [viewport, setViewport] = createSignal(windowWidth());
const [viewportHeight, setViewportHeight] = createSignal(windowHeight());
globalThis.addEventListener?.("resize", () => {
	setViewport(windowWidth());
	setViewportHeight(windowHeight());
});

/** The grid keeps at least this much beside an open inspector. */
const MIN_GRID = 240;

export const sidebarWidth = createSize(
	"zetta.sidebar",
	"--sidebar-width",
	() => 264,
	180,
	() => Math.min(560, viewport() * 0.5),
);

export const inspectorWidth = createSize(
	"zetta.inspector",
	"--inspector-width",
	() => 380,
	260,
	() => Math.min(960, viewport() - sidebarWidth.value() - MIN_GRID),
);

/** The tabs, the run bar, the status bar and a few result rows keep at least this much. */
const MIN_RESULT = 260;

/** The editor's height before it has more SQL than fits. */
const EDITOR_START = 180;
/** How tall the SQL in the editor is. The editor measures it. */
export const [sqlHeight, setSqlHeight] = createSignal(0);

/** Fits its SQL, up to half the window, until the viewer sets a height. */
export const editorHeight = createSize(
	"zetta.editor",
	"--editor-height",
	() => clamp(sqlHeight(), EDITOR_START, viewportHeight() / 2),
	72,
	() => viewportHeight() - MIN_RESULT,
);
