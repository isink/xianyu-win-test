<?php

/**
 * 冒烟探针：读 SQLite 库，输出联系人/组织/线索的计数与首行名称（JSON）。
 * 用法：php kr-probe.php <database.sqlite 绝对路径>
 * 只经 argv 传 ASCII 参数，业务数据从库里读，避免命令行中文转码问题。
 */

$db = $argv[1] ?? null;

if (! $db || ! file_exists($db)) {
    fwrite(STDERR, "db not found: {$db}\n");
    exit(2);
}

$pdo = new PDO('sqlite:'.$db);
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);

$out = [];

foreach (['persons', 'organizations', 'leads', 'users'] as $table) {
    $out[$table] = (int) $pdo->query("SELECT COUNT(*) FROM {$table}")->fetchColumn();
}

$out['person_name'] = $pdo->query('SELECT name FROM persons ORDER BY id LIMIT 1')->fetchColumn() ?: '';
$out['org_name'] = $pdo->query('SELECT name FROM organizations ORDER BY id LIMIT 1')->fetchColumn() ?: '';
$out['lead_title'] = $pdo->query('SELECT title FROM leads ORDER BY id LIMIT 1')->fetchColumn() ?: '';

echo json_encode($out, JSON_UNESCAPED_UNICODE)."\n";
