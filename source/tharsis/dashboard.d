/// First page of accounts, with what is theirs and what waits for them.
module tharsis.dashboard;

import std.typecons : Nullable;
import ddhttpd;
import tharsis.accounts : Account, AccountStore;
import tharsis.finder : RepositoryFinder;
import tharsis.git : Repository;
import tharsis.html : Html;
import tharsis.parts : PAGE_SIZE, putRepositories;
import tharsis.pull_pages : putPulls;
import tharsis.pulls : Pull, PullStore;
import tharsis.store : RepositoryStore;
import tharsis.web;

/// Serves the dashboard to accounts, and the home page.
final class Dashboard
{
	///
	this(RepositoryStore store, AccountStore accounts, RepositoryFinder finder, PullStore pulls)
	{
		this.store = store;
		this.accounts = accounts;
		this.finder = finder;
		this.pulls = pulls;
	}

	/// Add the routes of these to server.
	void addRoutes(HTTPServer server)
	{
		server.get("/", &replyFirst).head("/", &replyFirst);
		server.get("/about", &replyAbout).head("/about", &replyAbout);
	}

private:
	RepositoryStore store;
	AccountStore accounts;
	RepositoryFinder finder;
	PullStore pulls;

	/// Reply with the dashboard, or the home page for visitors.
	void replyFirst(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		if (viewer.account.isNull)
			replyHome(req, viewer);
		else
			putDashboard(req, viewer);
	}

	/// Reply with the home page.
	void replyAbout(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		replyHome(req, viewer);
	}

	/// Reply with the dashboard of viewer, who has an account.
	void putDashboard(ref HTTPRequest req, ref const Viewer viewer)
	{
		Html html;
		html.put(`<main class="wide"><div class="panel"><h1 class="panel-title">Waiting for your review</h1>`);
		putOpen(html, pulls.waitingFor(viewer.account.get), "Nothing is waiting for your review.");
		html.put(`</div><div class="panel"><h2 class="panel-title">Your open pull requests</h2>`);
		Pull[] own;
		foreach (ref Pull pull; pulls.openBy(viewer.account.get.id))
			// Access can be gone since
			if (finder.canRead(viewer, pull.repository))
				own ~= pull;
		putOpen(html, own, "You have no open pull requests.");
		html.put(`</div><div class="panel"><div class="panel-title"><h2>Your repositories</h2>`~
			`<a class="tools button" href="/new">New repository</a></div>`);
		Repository[] repos = store.ownedBy(viewer.account.get).list() ~
			finder.named(viewer, accounts.memberships(viewer.account.get));
		if (repos.length)
			putRepositories(html, accounts, repos);
		else
			html.put(`<p class="panel-body">You have no repositories yet.</p>`);
		html.put(`</div></main>`);
		replyPage(req, viewer, "Dashboard", html);
	}
}

private:

/// Write the newest of found, or a line of text if there are none.
void putOpen(ref Html html, Pull[] found, string none)
{
	if (found.length == 0)
	{
		html.putf!`<p class="panel-body">%s</p>`(none);
		return;
	}
	if (found.length > PAGE_SIZE)
	{
		html.putf!`<p class="panel-body">Only the newest %d of %d are listed.</p>`(PAGE_SIZE, found.length);
		found = found[0 .. PAGE_SIZE];
	}
	putPulls(html, found, true);
}
