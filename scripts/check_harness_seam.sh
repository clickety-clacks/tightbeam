#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

mechanics='CODEX_HOME|CLAUDE_CONFIG_DIR|codex-acp|claude-agent-acp|auth\.json|\.credentials\.json|settings\.json|hooks\.json|CLAUDE_CODE_OAUTH_TOKEN|CODEX_CONFIG'
# Keep the scanner usable with the tools available to System.cmd in the test.
identity_dispatch='case[[:space:]]+([[:alnum:]_]+\.)?harness[[:space:]]+do'

if grep -RnE "$mechanics" lib test/support/client_e2e.ex test/support/client_e2e \
  --exclude-dir=harness \
  --exclude-dir=pi_provider \
  --exclude=credentials.ex \
  --exclude=rails.ex
then
  echo "harness mechanic literal escaped Tightbeam.Harness.*" >&2
  exit 1
fi

# rails.ex carries parity-pinned historical mechanics in its documentation.
# Strip documentation and scan the executable remainder so the documentation
# carve-out cannot hide an implementation literal.
if perl -0777 -pe 's/\@(moduledoc|doc)\s+""".*?"""//sg' lib/tightbeam/rails.ex |
  grep -nE "$mechanics"
then
  echo "harness mechanic literal escaped into rails implementation" >&2
  exit 1
fi

# Keep rejecting branching on the harness even when the arms use variables.
if grep -RnE "$identity_dispatch" lib config test/support/client_e2e.ex test/support/client_e2e \
  --exclude-dir=harness \
  --exclude=credentials.ex \
  --exclude=rails.ex
then
  echo "harness identity dispatch or list escaped the registry" >&2
  exit 1
fi

perl -MFile::Find -MJSON::PP - priv/harness_registry.json "${1:-}" <<'PERL'
use strict;
use warnings;

open my $registry_file, '<:raw', $ARGV[0] or die "Cannot read harness registry: $!";
my $registry = decode_json(do { local $/; <$registry_file> });
my %names;
for my $row (@$registry) {
    for my $field (qw(id wire_name)) {
        my $name = $row->{$field};
        die "Missing harness registry $field\n" unless defined($name) && length($name);
        $names{$name} = 1;
    }
}
die "Empty harness registry\n" unless keys %names;
my $names = join '|', map { quotemeta } sort keys %names;
my $identity = qr/"($names)"|(?<![[:alnum:]_:]):($names)(?![[:alnum:]_])/;
my @hits;

sub scan {
    my ($file, $source) = @_;

    for my $line (split /\n/, $source) {
        $line =~ s/^\s+|\s+$//g;
        while ($line =~ /$identity/g) {
            my $name = $1 // $2;
            push @hits, join "\t", $file, $name, $line;
        }
    }
}

find({
    no_chdir => 1,
    preprocess => sub { grep { $_ ne 'harness' } @_ },
    wanted => sub {
        my $file = $File::Find::name;
        # The credential store owns provider and harness naming. Read rails
        # separately to preserve its single historical clause exemption.
        return unless -f $file && !-l $file;
        return if $file =~ m{/(?:credentials|rails)\.ex$};
        open my $source, '<:raw', $file or die "Cannot read $file: $!";
        scan($file, do { local $/; <$source> } // '');
    },
}, 'lib', 'config', 'test/support/client_e2e.ex', 'test/support/client_e2e');

my $rails = 'lib/tightbeam/rails.ex';
open my $rails_file, '<:raw', $rails or die "Cannot read $rails: $!";
my $source = do { local $/; <$rails_file> };
# The spawn-probe rule requires this exact inline guard.
$source =~ s{defp enabled_for_harness\?\(\%\{check: "spawn-probe"\}, harness\)\s+when harness in \[:codex, :pi, "codex", "pi"\],\s+do: true}{};
scan($rails, $source);
if ($source =~ /case[[:space:]]+(?:[[:alnum:]_]+\.)?harness[[:space:]]+do/) {
    die "harness identity dispatch escaped into rails implementation\n";
}
if ($ARGV[1] eq '--list-identities') {
    print "$_\n" for sort @hits;
    exit 0;
}

my $baseline = 'test/fixtures/harness_seam_legacy_literals.tsv';
open my $expected, '<:raw', $baseline or die "Cannot read $baseline: $!";
my %remaining;
while (my $row = <$expected>) {
    chomp $row;
    $remaining{$row}++;
}
my $failed = 0;
for my $hit (sort @hits) {
    if ($remaining{$hit}) {
        $remaining{$hit}--;
    } else {
        warn "new harness identity literal: $hit\n";
        $failed = 1;
    }
}
for my $row (sort keys %remaining) {
    for (1 .. $remaining{$row}) {
        warn "stale harness identity baseline entry: $row\n";
        $failed = 1;
    }
}
exit $failed;
PERL

if perl -0777 -ne 'exit 0 if /Homes\.home_path\([^)]*\).{0,240}File\.(write!?|ln_s!?|rm)/s; exit 1' \
  lib/tightbeam/credentials.ex
then
  echo "credentials writes a harness home outside reconcile_home/3" >&2
  exit 1
fi

if grep -nE 'case .*harness|if .*harness|unless .*harness|harness[[:space:]]*==' \
  test/harness_conformance_test.exs
then
  echo "shared harness conformance suite contains a harness branch" >&2
  exit 1
fi

"$root/scripts/check_provider_literals.sh"
