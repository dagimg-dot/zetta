import { expect, test } from "bun:test";
import { pageFolder } from "./base";

test("served at the root, the API is at /api/", () => {
	expect(pageFolder("/")).toBe("/");
	expect(pageFolder("/index.html")).toBe("/");
});

test("behind a proxy under /db, the API is at /db/api/ with or without the slash", () => {
	expect(pageFolder("/db/")).toBe("/db/");
	expect(pageFolder("/db")).toBe("/db/");
	expect(pageFolder("/db/index.html")).toBe("/db/");
	expect(pageFolder("/tools/db")).toBe("/tools/db/");
});
