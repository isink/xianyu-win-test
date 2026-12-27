<?php

/**
 * 冒烟 PDF 探针：在已安装的应用副本里用模型层建一张中文报价单，输出 quote_id（JSON）。
 * 用法：php kr-pdf-probe.php <应用副本绝对路径（正斜杠）>
 * 报价单走 HTTP 表单创建过于复杂，本地冒烟（local-smoke.sh）已验证模型层建单可行，这里同法。
 * argv 只传 ASCII 路径，中文业务数据写在本文件内（UTF-8），避免命令行转码问题。
 */

$base = $argv[1] ?? null;

if (! $base || ! file_exists($base.'/vendor/autoload.php')) {
    fwrite(STDERR, "app not found: {$base}\n");
    exit(2);
}

require $base.'/vendor/autoload.php';

$app = require $base.'/bootstrap/app.php';

$kernel = $app->make(Illuminate\Contracts\Console\Kernel::class);
$kernel->bootstrap();

$person = \Webkul\Contact\Models\Person::query()->orderBy('id')->first();

$product = \Webkul\Product\Models\Product::firstOrCreate(
    ['sku' => 'TEST-001'],
    ['name' => '中文产品测试', 'price' => 500, 'quantity' => 100]
);

$quote = \Webkul\Quote\Models\Quote::create([
    'subject' => '办公用品年度采购报价单',
    'person_id' => $person ? $person->id : 1,
    'user_id' => 1,
    'expired_at' => now()->addDays(30),
    'sub_total' => 1000,
    'grand_total' => 1000,
    'discount_percent' => 0,
    'discount_amount' => 0,
    'tax_amount' => 0,
    'adjustment_amount' => 0,
]);

$quote->items()->create([
    'name' => '中文产品测试',
    'sku' => 'TEST-001',
    'product_id' => $product->id,
    'quantity' => 2,
    'price' => 500,
    'total' => 1000,
    'discount_percent' => 0,
    'discount_amount' => 0,
    'tax_percent' => 0,
    'tax_amount' => 0,
]);

echo json_encode(['quote_id' => $quote->id])."\n";
