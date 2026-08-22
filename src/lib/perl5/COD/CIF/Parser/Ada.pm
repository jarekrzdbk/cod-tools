package COD::CIF::Parser::Ada;

use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use JSON::PP qw(decode_json);
use Symbol qw(gensym);

our $VERSION = '0.1.0';

sub new
{
    my ($class) = @_;
    return bless {}, $class;
}

sub _parser_binary
{
    return $ENV{CIF_ADA_PARSER} if defined $ENV{CIF_ADA_PARSER};
    my $path = File::Spec->catfile(
        dirname(__FILE__), qw(.. .. .. .. .. .. bin cif_parse)
    );
    return abs_path($path) // $path;
}

sub _recovery_requested
{
    my ($options) = @_;
    return 0 if ref($options) ne 'HASH';
    return 1 if $options->{fix_errors};
    return scalar grep { /^fix_/ && $options->{$_} } keys %{$options};
}

sub _run_parser
{
    my ($filename, $options) = @_;
    my $binary = _parser_binary();
    die "Ada CIF parser executable '$binary' is not executable\n" if !-x $binary;

    my @command = ($binary, $filename, '--cod-json');
    push @command, '--recover' if _recovery_requested($options);
    warn 'COD::CIF::Parser::Ada: executing ' . join(' ', @command) . "\n"
        if $ENV{CIF_ADA_TRACE};

    my $error_fh = gensym;
    my $pid = open3(undef, my $output_fh, $error_fh, @command);
    local $/;
    my $json = <$output_fh> // '';
    my $stderr = <$error_fh> // '';
    waitpid($pid, 0);

    die "Ada CIF parser produced no JSON output: $stderr" if $json eq '';
    my $result = eval { decode_json($json) };
    die "Ada CIF parser produced invalid JSON: $@${stderr}" if !defined $result;
    return $result;
}

sub _decimal_uncertainty
{
    my ($value) = @_;
    return undef if $value !~
        /^[-+]?(?:\d+(?:\.(\d*))?|\.((?:\d)+))(?:[eE]([-+]?\d+))?\((\d+)\)$/;
    my $fraction = defined($1) ? $1 : (defined($2) ? $2 : '');
    my $exponent = defined($3) ? $3 : 0;
    my $digits = $4;
    my $power = $exponent - length($fraction);
    return $digits . ('0' x $power) if $power >= 0;

    my $point = length($digits) + $power;
    return '0.' . ('0' x -$point) . $digits if $point <= 0;
    return substr($digits, 0, $point) . '.' . substr($digits, $point);
}

sub _extract_precision
{
    my ($value, $type) = @_;
    if (ref($type) eq 'ARRAY') {
        my (@precision, @important);
        for my $index (0 .. $#{$type}) {
            my ($item, $is_important) =
                _extract_precision($value->[$index], $type->[$index]);
            push @precision, $item;
            push @important, $is_important;
        }
        return (\@precision, scalar grep { $_ } @important) if grep { $_ } @important;
        return (undef, 0);
    }
    if (ref($type) eq 'HASH') {
        my %precision;
        for my $key (keys %{$type}) {
            my ($item, $is_important) =
                _extract_precision($value->{$key}, $type->{$key});
            $precision{$key} = $item if $is_important;
        }
        return (%precision ? (\%precision, 1) : (undef, 0));
    }
    if (defined($type) && $type eq 'FLOAT') {
        return (_decimal_uncertainty($value), 1);
    }
    if (defined($type) && $type eq 'INT') {
        return ($value =~ /\((\d+)\)$/ ? $1 : undef, 1);
    }
    return (undef, 0);
}

sub _postprocess_datablock
{
    my ($datablock, $version) = @_;
    $datablock->{cifversion} = { %{$version} };
    $datablock->{precisions} = {};
    for my $tag (keys %{$datablock->{types}}) {
        my ($precision, $important) = _extract_precision(
            $datablock->{values}{$tag}, $datablock->{types}{$tag}
        );
        $datablock->{precisions}{$tag} = $precision if $important;
    }
    _postprocess_datablock($_, $version) for @{$datablock->{save_blocks}};
}

sub _format_message
{
    my ($filename, $message) = @_;
    my $text = '[' . $message->{code} . '] ' . $message->{message};
    $text .= ' (corrected)' if $message->{corrected};
    if (eval { require COD::UserMessage; 1 }) {
        return COD::UserMessage::sprint_message({
            program   => $0,
            filename  => $filename,
            line_no   => $message->{lineno},
            column_no => $message->{columnno},
            err_level => $message->{status},
            message   => $text,
        });
    }
    return sprintf "%s: %s(%d,%d): %s, %s.\n",
        $0, $filename, $message->{lineno}, $message->{columnno},
        $message->{status}, $text;
}

sub parse
{
    my ($filename, $options) = @_;
    $options //= {};
    my $result = _run_parser($filename, $options);
    _postprocess_datablock($_, $_->{cifversion}) for @{$result->{datablocks}};

    my @messages = map { _format_message($filename, $_) } @{$result->{messages}};
    if (!$options->{no_print}) {
        my @errors = grep { $result->{messages}[$_]{status} eq 'ERROR' }
                     0 .. $#{$result->{messages}};
        print STDERR @messages;
        die "CIF parsing failed\n" if @errors;
    }
    return wantarray
        ? ($result->{datablocks}, $result->{nerrors}, \@messages)
        : $result->{datablocks};
}

sub parse_string
{
    my ($text, $options) = @_;
    my ($fh, $filename) = tempfile(SUFFIX => '.cif', UNLINK => 1);
    binmode $fh;
    print {$fh} $text;
    close $fh;
    return parse($filename, $options);
}

sub Run
{
    my ($self, $filename, $options) = @_;
    my ($data, $errors, $messages) = parse($filename, $options);
    $self->{YYData} = {
        ERRCOUNT       => $errors,
        ERROR_MESSAGES => $messages,
    };
    $self->{USER}{OPTIONS} = $options if ref($options) eq 'HASH';
    return $data;
}

sub YYData
{
    my ($self) = @_;
    return $self->{YYData};
}

1;
