#!/usr/bin/perl
# op-timeout.pl -- run a command with a deadline, no GNU timeout needed
# usage: op-timeout.pl SECONDS cmd [args...]
# stdin, stdout and stderr go straight to the command. exit codes:
#   command's own code, 128+N if it died on signal N, 124 on deadline
use strict;
use warnings;

my ($secs, @cmd) = @ARGV;
die "usage: op-timeout.pl SECONDS cmd [args...]\n" unless @cmd && defined $secs && $secs =~ /^\d+$/;

my $pid = fork();
die "fork: $!\n" unless defined $pid;
if (!$pid) {
    exec { $cmd[0] } @cmd or do {
        print STDERR "cannot run $cmd[0]\n";
        exit 127;
    };
}

my ($expired, $got, $stage, @tree) = (0, 0, 0);

# children of children too: a hung op must not leave helpers holding our pipes
sub descendants {
    my ($root) = @_;
    my %kids;
    open(my $ps, '-|', 'ps', '-A', '-o', 'pid=,ppid=') or return ();
    while (<$ps>) {
        my ($p, $pp) = split;
        push @{ $kids{$pp} }, $p if defined $pp;
    }
    close $ps;
    my (@all, @queue);
    @queue = ($root);
    while (@queue) {
        my $n = shift @queue;
        for my $k (@{ $kids{$n} || [] }) {
            push @all, $k;
            push @queue, $k;
        }
    }
    return @all;
}

# term first, kill whatever is left two seconds later
sub stop_tree {
    if ($stage == 0) {
        $stage = 1;
        @tree = ($pid, descendants($pid));
        kill 'TERM', @tree;
        alarm 2;
    } else {
        kill 'KILL', @tree;
    }
}

$SIG{ALRM} = sub { $expired = 1 if $stage == 0; stop_tree() };
for my $s (qw(HUP INT TERM)) {
    $SIG{$s} = sub { $got = $s; stop_tree() };
}
alarm $secs if $secs > 0;

my $r;
do { $r = waitpid($pid, 0) } while ($r == -1 && $!{EINTR});
alarm 0;

exit 124 if $expired;
if ($got) {
    my %num = (HUP => 1, INT => 2, TERM => 15);
    exit 128 + $num{$got};
}
exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
