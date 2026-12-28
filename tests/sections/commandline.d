/// Options, and accounts from the command line.
module sections.commandline;

import std.file : exists, mkdir;
import std.format : format;
import std.string : stripRight;
import harness;

///
void testCommandLine()
{
	string projects = work ~ "/projects";
	string folder = work ~ "/data";
	mkdir(projects);
	refused("both modes", "together", binary, "--data", folder, "--browse", projects);
	refused("admin without data", "--admin needs", binary, "--admin", "root");
	refused("no mode", "--browse DIR", binary, "--port", "0");
	refused("empty data", "--data DIR", binary, "--port", "0", "--data", "");
	refused("empty browse", "--data DIR", binary, "--port", "0", "--browse", "");
	refused("missing folder", "Not a folder", binary, "--port", "0", "--browse", work ~ "/missing");
	refused("no pushes at all", "at least 1", binary, "--port", "0", "--data", folder, "--max-push", "0");
	refused("no uploads at all", "at least 1", binary, "--port", "0", "--data", folder, "--max-upload", "0");
	refused("no visits at all", "at least 1", binary, "--port", "0", "--data", folder, "--visitor-rate", "0");
	refused("rate without header", "needs --visitor-header", binary, "--port", "0", "--data", folder,
		"--visitor-rate", "5");
	refused("bad search", "all, accounts, or none", binary, "--port", "0", "--data", folder, "--search", "some");
	refused("search without accounts", "needs --data", binary, "--port", "0", "--browse", projects,
		"--search", "accounts");
	refused("empty header", "name of a header", binary, "--port", "0", "--data", folder, "--visitor-header", "");
	refused("SSH without data", "needs --data", binary, "--port", "0", "--browse", projects,
		"--ssh-url", "ssh://git@a");
	refused("bad SSH address", "address like", binary, "--port", "0", "--data", folder, "--ssh-url", "git@a:b");
	refused("web address without SSH", "needs --ssh-url", binary, "--port", "0", "--data", folder,
		"--web-url", "https://a");
	refused("bad web address", "address like", binary, "--port", "0", "--data", folder, "--ssh-url", "ssh://git@a",
		"--web-url", "https://a/b");
	ok("help", binary, "--help");
	check("nothing created", exists(folder) == false, "there is a data folder");

	string setAdmin(string name, string password)
	{
		return finish(start([binary, "--data", folder, "--admin", name], password ~ "\n")).output.stripRight;
	}

	same("create admin", setAdmin("root", "password1"), "Created root");
	version (Posix)
	{
		import std.file : getAttributes;
		same("private data", format("%o %o", getAttributes(folder) & 0xFFF,
			getAttributes(folder ~ "/accounts.db") & 0xFFF), "700 600");
	}
	has("bad admin name", setAdmin("a/b", "password1"), "Names have");
	has("short admin password", setAdmin("root", "short"), "at least 8");
	removeFolder(folder);

	serveForge();
	same("is no admin", status("alice", url ~ "/users"), "403");
	same("make admin", setAdmin("ALICE", "password2"), "Updated alice");
	same("session ended", status("alice", url ~ "/account"), format("303 %s/login?next=/account", url));
	same("old password", login("alice"), "403");
	same("new password", login("alice", "password2"), "303");
	same("is admin", status("alice", url ~ "/users"), "200");
}
