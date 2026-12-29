#!/usr/bin/env rdmd
/// Check a running Tharsis using curl and git, on temporary data only.
///
/// Usage: rdmd tests/integration.d [--binary FILE] [SECTION...]
///
/// Sections run at once, each on servers and data of its own.
/// NOTE: Needs curl 7.84, git, and ssh-keygen in PATH.
module integration;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.signal : signal, SIGINT, SIGTERM;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import std.file : exists;
import std.getopt : defaultGetoptPrinter, getopt, GetoptResult;
import std.parallelism : totalCPUs;
import std.path : absolutePath, buildNormalizedPath, dirName;
import std.process : Config, spawnProcess, wait;
import std.stdio : stderr, writefln, writeln;
import harness;
import sections.access : testAccess;
import sections.accounts : testAccounts;
import sections.archives : testArchives;
import sections.blame : testBlame;
import sections.branches : testBranches;
import sections.browse : testBrowse;
import sections.busy : testBusy;
import sections.cleanup : testCleanup;
import sections.commandline : testCommandLine;
import sections.create : testCreate;
import sections.dashboard : testDashboard;
import sections.deleteaccounts : testDeleteAccounts;
import sections.feeds : testFeeds;
import sections.forks : testForks;
import sections.guessing : testGuessing;
import sections.history : testHistory;
import sections.issues : testIssues;
import sections.limits : testLimits;
import sections.login : testLogin;
import sections.manage : testManage;
import sections.merging : testMerging;
import sections.pages : testPages;
import sections.password : testPassword;
import sections.protection : testProtection;
import sections.pulls : testPulls;
import sections.pushes : testPushes;
import sections.releases : testReleases;
import sections.reviewing : testReviewing;
import sections.search : testSearch;
import sections.searchaccess : testSearchAccess;
import sections.settings : testSettings;
import sections.ssh : testSsh;
import sections.tokens : testTokens;
import sections.transport : testTransport;

/// All sections by name.
immutable void function()[string] SECTIONS;

shared static this()
{
	SECTIONS = [
		"access":          &testAccess,
		"accounts":        &testAccounts,
		"archives":        &testArchives,
		"blame":           &testBlame,
		"branches":        &testBranches,
		"browse":          &testBrowse,
		"busy":            &testBusy,
		"cleanup":         &testCleanup,
		"command-line":    &testCommandLine,
		"create":          &testCreate,
		"dashboard":       &testDashboard,
		"delete-accounts": &testDeleteAccounts,
		"feeds":           &testFeeds,
		"forks":           &testForks,
		"guessing":        &testGuessing,
		"history":         &testHistory,
		"issues":          &testIssues,
		"limits":          &testLimits,
		"login":           &testLogin,
		"manage":          &testManage,
		"merging":         &testMerging,
		"pages":           &testPages,
		"password":        &testPassword,
		"protection":      &testProtection,
		"pulls":           &testPulls,
		"pushes":          &testPushes,
		"releases":        &testReleases,
		"reviewing":       &testReviewing,
		"search":          &testSearch,
		"search-access":   &testSearchAccess,
		"settings":        &testSettings,
		"ssh":             &testSsh,
		"tokens":          &testTokens,
		"transport":       &testTransport,
	];
}

/// Section on a thread of its own.
final class Run
{
	/// Name of the section
	string name;
	/// What it found, once joined
	Results results;

	/// Create a run of the section called name, starting when a job is free.
	this(string name, Semaphore jobs)
	{
		this.name = name;
		this.jobs = jobs;
		thread = new Thread(&run);
		thread.start();
	}

	/// Wait for the section to end.
	void join()
	{
		thread.join();
	}

private:
	Semaphore jobs;
	Thread thread;

	/// Run the section.
	void run()
	{
		jobs.wait();
		scope(exit) jobs.notify();
		results = runSection(name, SECTIONS[name]);
	}
}

/// Ask everything to stop.
extern (C) void onSignal(int) nothrow @nogc
{
	atomicStore(interrupted, true);
}

/// Run sections and report. Exit code.
int main(string[] args)
{
	import std.algorithm.sorting : sort;
	import std.array : array;

	string file;
	GetoptResult opts;
	try
		opts = getopt(args, "binary", "Check this program (default: build it first)", &file);
	catch (Exception ex)
	{
		stderr.writeln("error: ", ex.msg);
		return 1;
	}
	string[] names = SECTIONS.keys.sort.array;
	if (opts.helpWanted)
	{
		defaultGetoptPrinter("Usage: integration.d [--binary FILE] [SECTION...]", opts.options);
		writefln("Sections: %-(%s %)", names);
		return 0;
	}
	if (args.length > 1)
		names = args[1 .. $];
	foreach (string name; names)
	{
		if (name in SECTIONS)
			continue;
		stderr.writefln("error: No section called '%s'", name);
		return 1;
	}

	if (file.length == 0)
	{
		string project = dirName(dirName(__FILE_FULL_PATH__));
		if (wait(spawnProcess(["dub", "build", "-q"], null, Config.none, project)))
			return 1;
		version (Windows)
			file = project ~ "/tharsis.exe";
		else
			file = project ~ "/tharsis";
	}
	binary = buildNormalizedPath(absolutePath(file));
	if (exists(binary) == false)
	{
		stderr.writefln("error: No file at '%s'", binary);
		return 1;
	}

	signal(SIGINT, &onSignal);
	signal(SIGTERM, &onSignal);
	createTop();
	scope(exit) removeFolder(top);

	Results setup = runSection("setup", &createAccounts);
	if (setup.failed)
	{
		writefln("%-(%s\n%)", atomicLoad(interrupted) ? ["Interrupted"] : setup.failures);
		return 1;
	}

	Semaphore jobs = new Semaphore(totalCPUs);
	Run[] runs;
	foreach (string name; names)
		runs ~= new Run(name, jobs);
	size_t checks, failed;
	foreach (Run run; runs)
	{
		run.join();
		if (atomicLoad(interrupted))
			continue;
		checks += run.results.checks;
		failed += run.results.failed;
		foreach (string failure; run.results.failures)
			writefln("%s: FAIL: %s", run.name, failure);
	}
	if (atomicLoad(interrupted))
	{
		writeln("Interrupted");
		return 1;
	}
	writefln("%d checks, %d failed", checks, failed);
	return failed ? 1 : 0;
}
