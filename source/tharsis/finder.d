/// Finding the repositories a viewer can read.
module tharsis.finder;

import std.typecons : Nullable;
import ddhttpd;
import tharsis.accounts : Access, Account, AccountName, AccountStore;
import tharsis.copies : Copies, CopyRunning, CopyState;
import tharsis.git : cut, Repository;
import tharsis.store : RepositoryStore;
import tharsis.web : LoginRequired, Viewer;

/// Looks up repositories for pages.
final class RepositoryFinder
{
	/// Look in store. Without accounts, everyone can read everything.
	this(RepositoryStore store, AccountStore accounts, Copies copies)
	{
		this.store = store;
		this.accounts = accounts;
		this.copies = copies;
	}

	/// Repository named in the URL, checked to be readable by viewer. Everything
	/// about a repository has to go through here. Missing ones look the same as
	/// those the viewer cannot read.
	Repository find(ref HTTPRequest req, ref const Viewer viewer)
	{
		Nullable!Repository repo;
		if (accounts)
		{
			Nullable!Account account = owner(req);
			if (account.isNull == false)
			{
				string name = account.get.name ~ "/" ~ req.params["repo"];
				// Asked first, as it can end meanwhile
				CopyState copy = viewer.manages(name) ? copies.state(name) : CopyState.none;
				repo = store.ownedBy(account.get).find(req.params["repo"]);
				if (repo.isNull && copy == CopyState.running)
					throw new CopyRunning(name);
				if (repo.isNull && copy == CopyState.failed)
				{
					copies.dismiss(name);
					throw new HTTPServerException(HTTPStatus.internalServerError,
						"This repository could not be copied, try to fork it again");
				}
			}
		}
		else
			repo = store.find(req.params["repo"]);
		if (repo.isNull || canRead(viewer, repo.get.name) == false)
			refuse(req, viewer);
		return repo.get;
	}

	/// Account named in the URL as the owner, or null if there is none.
	Nullable!Account owner(ref HTTPRequest req)
	{
		Nullable!AccountName name = AccountName.parse(req.params["owner"]);
		return name.isNull ? Nullable!Account() : accounts.find(name.get);
	}

	/// Repositories with these full names that exist and viewer can read.
	Repository[] named(ref const Viewer viewer, string[] names)
	{
		Repository[] found;
		foreach (string name; names)
		{
			Nullable!Repository repo = byName(name);
			if (repo.isNull == false)
				found ~= repo.get;
		}
		return readable(viewer, found);
	}

	/// Repository with this full name, or null if there is none.
	/// NOTE: Pages use the others, as this does not care who asks.
	Nullable!Repository byName(string name)
	{
		string folder = name;
		Nullable!AccountName parsed = AccountName.parse(cut(folder, '/'));
		if (parsed.isNull)
			return Nullable!Repository();
		Nullable!Account account = accounts.find(parsed.get);
		if (account.isNull)
			return Nullable!Repository();
		return store.ownedBy(account.get).find(folder);
	}

	/// Full names of the repositories of all accounts.
	/// NOTE: Does not care who asks either.
	string[] all()
	{
		string[] names;
		foreach (ref Account account; accounts.list())
			foreach (ref Repository repo; store.ownedBy(account).list())
				names ~= repo.name;
		return names;
	}

	/// Repositories among repos that viewer can read.
	Repository[] readable(ref const Viewer viewer, Repository[] repos)
	{
		Repository[] found;
		foreach (ref Repository repo; repos)
			if (canRead(viewer, repo.name))
				found ~= repo;
		return found;
	}

	/// True if viewer can read the repository called name.
	bool canRead(ref const Viewer viewer, string name)
	{
		return accounts is null || accounts.access(viewer.account, name) >= Access.read;
	}

private:
	RepositoryStore store;
	/// Null when browsing a folder
	AccountStore accounts;
	Copies copies;
}

/// Throw a 404, or send visitors to log in.
noreturn refuse(ref HTTPRequest req, ref const Viewer viewer)
{
	if (viewer.accounts && viewer.account.isNull)
		throw new LoginRequired(req);
	throw new HTTPServerException(HTTPStatus.notFound, "Repository not found");
}

