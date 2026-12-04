import { describe, expect, test } from "bun:test";
import { assemble, noticeSlot } from "./signin";

const link = '<link rel="stylesheet" href="./signin.css" />';

describe("the sign-in page build", () => {
	test("inlines the stylesheet and keeps only the notice slot among comments", () => {
		const page = assemble(
			`<!-- about -->\n<head>${link}</head>\n<form><!-- why -->${noticeSlot}</form>`,
			"a{}",
		);
		expect(page).toContain("<style>a{}</style>");
		expect(page).not.toContain("about");
		expect(page).not.toContain("why");
		expect(page.split(noticeSlot).length).toBe(2);
	});

	test("a page with no notice slot, or two, fails the build", () => {
		expect(() => assemble(link, "")).toThrow("one notice slot");
		expect(() => assemble(link + noticeSlot + noticeSlot, "")).toThrow("one notice slot");
	});

	test("a style attribute fails the build, since the policy would block it", () => {
		expect(() => assemble(`${link}${noticeSlot}<p style="x">`, "")).toThrow("style attributes");
	});

	test("the real page assembles", async () => {
		const html = await Bun.file(new URL("../signin/index.html", import.meta.url)).text();
		expect(assemble(html, "a{}")).toContain('<form method="post"');
	});
});
