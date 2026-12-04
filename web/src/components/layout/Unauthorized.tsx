import { Button } from "../ui/Button";
import { Icon } from "../ui/icons";
import "./unauthorized.css";

/** Shown when the API stops accepting this browser's session, which a new token does. */
export function Unauthorized() {
	return (
		<div class="gate">
			<div class="card" role="alert">
				<h1>
					<Icon name="lock" size={16} />
					This session has ended
				</h1>
				<p>
					zetta no longer accepts this browser's session, because it was restarted with a different
					token. Sign in again with the new one, or open the new link zetta printed.
				</p>
				<Button variant="primary" class="again" onClick={() => location.reload()}>
					Sign in again
				</Button>
			</div>
		</div>
	);
}
