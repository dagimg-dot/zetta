/**
 * The folder the page was served from, ending in a slash: `/` on its own, `/db/` when a proxy
 * serves zetta under `/db`. The API sits beside the page, so its calls resolve against this.
 * The page answers at its folder, at `index.html` in it, and at the folder without the slash.
 */
export function pageFolder(pathname: string): string {
	if (pathname.endsWith("/")) return pathname;
	if (pathname.endsWith("/index.html")) return pathname.slice(0, -"index.html".length);
	return `${pathname}/`;
}
