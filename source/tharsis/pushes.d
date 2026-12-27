/// What follows a push: the first default branch, pull requests, and lines for whoever pushed.
module tharsis.pushes;

import std.conv : text;
import std.typecons : Nullable;
import ddlogger;
import tharsis.accounts : AccountName, AccountStore;
import tharsis.finder : RepositoryFinder;
import tharsis.git;
import tharsis.html : encodeUrl;
import tharsis.parts : pageUrl;
import tharsis.protection : Protections;
import tharsis.pull_sync : PullSync;
import tharsis.pulls : Pull, PullStore;
import tharsis.web : Viewer;

/// Follows pushes to all repositories.
final class Pushes
{
	///
	this(AccountStore accounts, RepositoryFinder finder, PullStore pulls, PullSync sync, Protections protections)
	{
		this.accounts = accounts;
		this.finder = finder;
		this.pulls = pulls;
		this.sync = sync;
		this.protections = protections;
	}

	/// Look at repo before the account called user pushes to it. Links start with site,
	/// and are left out if it is null. The repository has to be held until the push is finished.
	Push begin(Repository repo, string user, string site)
	{
		return new Push(this, repo, user, site);
	}

private:
	AccountStore accounts;
	RepositoryFinder finder;
	PullStore pulls;
	PullSync sync;
	Protections protections;
}

/// Push being taken.
final class Push
{
	/// What it has to leave alone.
	const Guard guard;

	/// Handle what changed, once git is done. Lines to show to the user, only the first time.
	string[] finish()
	{
		if (over)
			return null;
		over = true;
		scope(exit) all.sync.request(repo.name);
		// The push itself went well
		try
			return follow();
		catch (Exception ex)
			logWarning("Cannot follow the push to %s: %s", repo.name, ex.msg);
		return null;
	}

private:
	/// Most branches to show links for. More are likely a copy of another repository.
	enum size_t LINKS_MAX = 3;

	Pushes all;
	Repository repo;
	string user;
	string site;
	/// Commits by branch, before the push
	// NOTE: Has no trace of who changed what, so pushes at the same time can get each other's links
	ObjectId[string] before;
	bool over;

	///
	this(Pushes all, Repository repo, string user, string site)
	{
		this.all = all;
		this.repo = repo;
		this.user = user;
		this.site = site;
		guard = all.protections.guard(repo);
		foreach (ref Ref branch; branches())
			before[branch.path] = branch.commit;
	}

	/// Branches there are now, most recent first.
	Ref[] branches()
	{
		Ref[] found;
		foreach (ref Ref item; repo.refs())
			if (item.kind == Ref.Kind.branch)
				found ~= item;
		return found;
	}

	/// Handle what changed. Lines to show.
	string[] follow()
	{
		Ref[] now = branches();
		string[] lines;
		if (before.length == 0)
		{
			if (string name = adopt(now))
				lines = [name ~ " is the default branch now."];
		}
		else if (site)
			lines = links(now);
		return lines.length ? "" ~ lines ~ "" : null;
	}

	/// Make one of the first branches the default if that one does not exist. Its name, or
	/// null if nothing changed.
	string adopt(Ref[] now)
	{
		string current = repo.currentBranch();
		foreach (ref Ref branch; now)
			if (branch.path == current)
				return null;
		if (now.length == 0 || current is null || repo.isCheckedOut(current))
			return null;
		string chosen = now[0].path;
		foreach (string usual; ["master", "main"])
			foreach (ref Ref branch; now)
				if (branch.path == usual)
					chosen = usual;
		repo.switchTo(chosen, user);
		logInfo("The first push of %s made %s the default branch of %s", user, chosen, repo.name);
		return chosen;
	}

	/// Lines with links to the pull requests of branches that changed, or to open one.
	string[] links(Ref[] now)
	{
		Ref[] changed;
		foreach (ref Ref branch; now)
		{
			ObjectId *old = branch.path in before;
			if (old is null || *old != branch.commit)
				changed ~= branch;
		}
		if (changed.length == 0 || changed.length > LINKS_MAX)
			return null;

		Viewer viewer = Viewer(true, all.accounts.find(AccountName.parse(user).get));
		Pull[] open = all.pulls.affectedBy(repo.name);
		string head = repo.currentBranch();
		string[] lines;
		foreach (ref Ref branch; changed)
		{
			bool known;
			foreach (ref Pull pull; open)
			{
				if (pull.source != repo.name || pull.sourceBranch != branch.path)
					continue;
				known = true;
				// It can be for a repository that is private by now
				foreach (ref Repository target; all.finder.named(viewer, [pull.repository]))
					lines ~= [text("Pull request #", pull.number, " has ", branch.path, ":"),
						text("  ", site, pageUrl(target, "pulls/"), pull.number)];
			}
			if (known == false && branch.path != head && hasNews(branch, head))
				lines ~= ["Open a pull request for " ~ branch.path ~ ":",
					"  " ~ site ~ pageUrl(repo, "pulls/new") ~ "?from=" ~ encodeUrl(branch.path)];
		}
		return lines;
	}

	/// True if branch has commits to merge into the one called head.
	bool hasNews(ref const Ref branch, string head)
	{
		Nullable!ObjectId into = repo.branch(head);
		if (into.isNull)
			return false;
		Nullable!ObjectId base = repo.mergeBase(branch.commit, into.get);
		return base.isNull == false && base.get != branch.commit;
	}
}
