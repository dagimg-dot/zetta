import { createSignal } from "solid-js";
import type { PanelSize } from "../../stores/layout";
import { tip } from "./Tip";
import "./splitter.css";

/** Arrow keys move this far; Shift moves four times as far. */
const STEP = 16;
/** A press that moves less than this is a click, which must not fix the panel at its size. */
const DRAG_START = 3;

/**
 * A drag handle on a panel's edge. `edge` says which edge it sits on, so dragging away from the
 * panel grows it. Arrow keys resize it, Home and End jump to the limits, and a double click or
 * Enter puts it back to its first size.
 */
export function Splitter(props: {
	size: PanelSize;
	edge: "left" | "right" | "bottom";
	label: string;
}) {
	const [dragging, setDragging] = createSignal(false);
	const grow = () => (props.edge === "left" ? -1 : 1);
	const vertical = () => props.edge === "bottom";
	const along = (e: PointerEvent) => (vertical() ? e.clientY : e.clientX);

	const onPointerDown = (e: PointerEvent) => {
		if (e.button !== 0) return;
		e.preventDefault();
		const el = e.currentTarget as HTMLElement;
		el.setPointerCapture(e.pointerId);
		const from = along(e);
		const start = props.size.value();
		setDragging(true);
		document.body.classList.add("resizing");
		document.body.classList.toggle("resizing-rows", vertical());
		let moved = false;
		const move = (m: PointerEvent) => {
			const by = along(m) - from;
			moved ||= Math.abs(by) >= DRAG_START;
			if (moved) props.size.set(start + by * grow());
		};
		const end = () => {
			setDragging(false);
			document.body.classList.remove("resizing", "resizing-rows");
			el.removeEventListener("pointermove", move);
			el.removeEventListener("pointerup", end);
			el.removeEventListener("pointercancel", end);
		};
		el.addEventListener("pointermove", move);
		el.addEventListener("pointerup", end);
		el.addEventListener("pointercancel", end);
	};

	const onKeyDown = (e: KeyboardEvent) => {
		const w = props.size;
		const step = e.shiftKey ? STEP * 4 : STEP;
		if (e.key === (vertical() ? "ArrowDown" : "ArrowRight")) w.set(w.value() + step * grow());
		else if (e.key === (vertical() ? "ArrowUp" : "ArrowLeft")) w.set(w.value() - step * grow());
		else if (e.key === "Home") w.set(w.min);
		else if (e.key === "End") w.set(w.max());
		else if (e.key === "Enter") w.reset();
		else return;
		e.preventDefault();
	};

	return (
		// biome-ignore lint/a11y/useSemanticElements: an <hr> cannot take focus or be dragged; a focusable separator is the ARIA window splitter pattern.
		<div
			class="splitter"
			classList={{ [props.edge]: true, dragging: dragging() }}
			role="separator"
			aria-orientation={vertical() ? "horizontal" : "vertical"}
			aria-label={props.label}
			aria-valuenow={props.size.value()}
			aria-valuemin={props.size.min}
			aria-valuemax={Math.round(props.size.max())}
			tabIndex={0}
			{...tip(`${props.label}. Double-click to reset`, undefined, props.edge)}
			onPointerDown={onPointerDown}
			onDblClick={() => props.size.reset()}
			onKeyDown={onKeyDown}
		/>
	);
}
