<?php

declare(strict_types=1);

// Based on the per-package .php-cs-fixer.php of opentelemetry-php-contrib, with
// PER Coding Style (the successor to PSR-2 and PSR-12) as the base rule set.
$finder = PhpCsFixer\Finder::create()
    ->in(__DIR__)
    ->exclude(['vendor', 'var'])
    ->append([__FILE__]);

return (new PhpCsFixer\Config())
    ->setRiskyAllowed(true)
    ->setCacheFile(__DIR__ . '/var/cache/.php-cs-fixer.cache')
    ->setRules([
        '@PER-CS' => true,
        'array_syntax' => ['syntax' => 'short'],
        'blank_line_after_opening_tag' => true,
        'blank_line_before_statement' => true,
        'cast_spaces' => true,
        'concat_space' => ['spacing' => 'one'],
        'declare_equal_normalize' => ['space' => 'none'],
        'declare_strict_types' => true,
        'echo_tag_syntax' => true,
        'include' => true,
        'is_null' => true,
        'lowercase_cast' => true,
        'modernize_types_casting' => true,
        'new_with_parentheses' => true,
        'no_extra_blank_lines' => true,
        'no_leading_import_slash' => true,
        'no_unused_imports' => true,
        'no_useless_else' => true,
        'no_useless_return' => true,
        'ordered_imports' => true,
        'php_unit_construct' => true,
        'phpdoc_order' => true,
        'phpdoc_scalar' => true,
        'phpdoc_types' => true,
        'short_scalar_cast' => true,
        'single_line_comment_style' => true,
        'single_quote' => true,
        'trailing_comma_in_multiline' => true,
        'type_declaration_spaces' => true,
        'yoda_style' => false,
    ])
    ->setFinder($finder);
