/// Issues and pull requests that text refers to, like "#12" and "!12".
module tharsis.references;

import std.conv : text;
import std.typecons : Nullable, nullable;
import tharsis.accounts : AccountStore;
import tharsis.git : Repository;
import tharsis.issues : Issue, IssueStore;
import tharsis.linker : Linker, Reference;
import tharsis.parts : pageUrl;
import tharsis.pulls : Pull, PullStore;

/// Looks up what text refers to.
final class References
{
	///
	this(AccountStore accounts, IssueStore issues, PullStore pulls)
	{
		this.accounts = accounts;
		this.issues = issues;
		this.pulls = pulls;
	}

	/// Issue or pull request of repo, by the sign before its number, or null if there is none.
	/// NOTE: Only for those who can read repo, as it tells the title.
	Nullable!Reference find(ref const Repository repo, char sign, long number)
	{
		switch (sign)
		{
		case '#':
			if (accounts.hasIssues(repo.name) == false)
				break;
			Nullable!Issue issue = issues.find(repo.name, number);
			if (issue.isNull)
				break;
			return nullable(Reference(pageUrl(repo, text("issues/", number)),
				text(issue.get.title, " (", issue.get.state, ")"), issue.get.created));
		case '!':
			Nullable!Pull pull = pulls.find(repo.name, number);
			if (pull.isNull)
				break;
			return nullable(Reference(pageUrl(repo, text("pulls/", number)),
				text(pull.get.title, " (", pull.get.state, ")"), pull.get.created));
		default:
		}
		return Nullable!Reference();
	}

	/// Linker for text about repo, like the commits on a page.
	Linker linker(Repository repo)
	{
		return new Linker((char sign, long number) => find(repo, sign, number));
	}

private:
	AccountStore accounts;
	IssueStore issues;
	PullStore pulls;
}
