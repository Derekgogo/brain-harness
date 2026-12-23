# NestJS 后端代码风格与习惯技能

用途：给所有 AI 看。写 `your-project/node_nest` 这类 NestJS 后端代码前先读本技能，按用户既有习惯落地，不要自造架构。

适用范围：

- 项目：`{{PROJECTS_ROOT}}\your-project\node_nest`
- 技术栈：NestJS 8 + TypeORM 0.2.2 + MySQL + JWT/Passport + class-validator + Swagger + Redis + Schedule + Throttler。
- 不套用到其他项目；每个项目有自己的规则时，以该项目规则为准。

## 1. 总原则

- 先找同类业务模块照着写，不自造新架构。
- 业务交付优先：代码要能落地、能排错、能兼容旧库，不追求教科书式抽象。
- Controller 薄，Service 厚；公共能力放 `common/`，通用函数放 `utils/`。
- 服务端必须兜底校验：权限、数据范围、重复、库存、状态、必填条件不能只靠前端。
- 响应结构、错误码、日志表、权限口径保持稳定，不因为个人习惯改动。

## 2. 目录与模块

- 业务模块统一放 `src/modules/业务名/`。
- 模块内部按 `xxx.controller.ts` + `xxx.service.ts` + `xxx.module.ts` + `dto/` + `entities/` 组织。
- 公共拦截器、过滤器、守卫、枚举、Redis、微信、上传等放 `src/common/`。
- 通用工具放 `src/utils/`；定时任务放 `src/tasks/`；WebSocket 事件放 `src/events/`。
- 新增接口前先在 `app.module.ts` 注册模块；不要散落临时脚本替代正式模块。

## 3. Controller 习惯

- 接口基本用 `@Post`，接口名直接对应业务动作：`xxxList`、`xxxAdd`、`xxxUpdate`、`xxxDel`、`xxxDetail`。
- Controller 只做四件事：挂 Swagger、挂操作日志、接收 DTO、转发 Service。
- 常用注解组合：`@ApiTags`、`@ApiBearerAuth`、`@ApiHeader('X-CSRF-TOKEN')`、`@ApiOperation`、`@UseInterceptors(new LoggingInterceptor(...))`。
- 当前用户 uid 从 `req.body.uid` 取，因为 `JwtAuthGuard` 把 uid 注入请求体；不要改成 `req.user`。
- Controller 不写业务校验、数据库查询、状态流转细节。

## 4. Service 习惯

- Service 承担业务校验、重复检查、敏感词、数据权限、库存计算、状态流转、日志留痕、通知。
- 复杂流程拆成 `handleXxx` 私有方法：`handleCheckXxx`、`handleAssertXxx`、`handleCalcXxx`、`handleInsertXxx`。
- 预检和正式提交要共用同一套校验入口，防止绕过页面直接调接口创建不完整数据。
- 新增/更新/删除前先查重或查引用；有历史关联的数据优先停用，不轻易物理删除。
- 通知、日志、订阅消息等附加动作失败不能影响主业务结果。
- 返回值统一走 `msgService.success()` / `msgService.fail()`；列表返回 `{ total, data }`。

## 5. DTO / Entity / Enum

- DTO 用 class 声明，字段带 `@ApiProperty`；分页字段要有限制，必要时用 `@Type(() => Number)` 做转换。
- 列表 DTO 支持 `isAll=1` 时返回下拉全量；普通列表必须分页，`pageSize` 要有上限。
- Entity 继承 `BaseEntity`，表名用 `g_xxx`；字段写清 `type`、`length`、`nullable`、`default`、`comment`。
- 状态、类型、权限、操作类型等统一放 `common/enum`，不要在业务代码里散落魔法值。
- 时间字段沿用 `BaseEntity` 的兼容写法；生产环境 `synchronize` 为 false，改实体不等于改表。

## 6. 数据库与旧库兼容

- 优先用 `createQueryBuilder()`；字符串条件统一用 `:param` 绑定，避免拼接 SQL。
- TypeORM 0.2 的 select 必须带 alias，例如 `stepRecord.workOrderId`；不要直接 select 裸属性名。
- 旧库可能缺列时，动态探测列是否存在；缺失就从查询字段中剔除，不用默认全列查询。
- 计数和列表必须用同一套 where 条件；分页参数、非表字段要先剔除，避免误入 where。
- 批量删除前先查出被删对象和名称，便于业务留痕；删除后写操作日志要限长。
- SQL 迁移脚本、补列、线上执行必须先备份并取得用户授权；AI 不擅自执行 SQL。

## 7. 权限与安全

- 默认全局 JWT 守卫；公开接口才使用 `@NoAuth`。
- 接口级权限用服务端断言，不靠前端按钮隐藏；取不到 uid 一律拒绝，不 fail-open。
- `admin` 和 `*` 视为超级权限；其他权限按 `g_role_list.perms` 判断。
- 数据范围和接口权限是两件事：perms 决定能不能调接口，dataScope 决定能看到哪些行。
- 启动时校验 JWT_SECRET / DB_PWD 等关键配置；弱口令、空配置要按项目规则拒绝或告警。
- 不输出、不复制、不修改 `.env`、密钥、Token、Cookie、生产配置。

## 8. 日志、错误与附加动作

- 成功响应由 `ResponseInterceptor` 统一包装；错误响应由 `HttpExceptionFilters` 统一包装。
- 错误日志后台写入，失败只打印，不改变前端拿到的错误信息和状态码。
- 写日志前统一脱敏请求参数；长内容要限长。
- 关键数据变更要有业务留痕，复用项目已有日志表，不新造表。
- 通知失败、模板缺失、网络异常不能影响主业务流程。
- 不随便增删响应字段；接口返回结构变化时先说明影响范围并等用户确认。

## 9. 注释习惯

- 文件头保留现有固定信息：coding / Time / Author / File / web / Software；新文件按同类文件复制。
- 注释重点写“为什么”：背景、根因、旧实现问题、修复方案、兼容限制、不能改的原因。
- 对并发撞号、旧库缺列、TypeORM alias、权限兜底、通知失败不影响主流程这类坑，必须写清原因。
- 普通增删改查少写废话注释；不写大段过程日记，详细流水放收件箱或工单。

## 10. AI 施工清单

1. 先读 `AGENTS.md`、本技能和同类业务模块，再确定改动范围。
2. 新增功能按 `controller + service + module + dto/ + entities/` 落位。
3. Controller 保持薄，只挂注解、接 DTO、转 Service。
4. Service 按 `handleXxx` 拆步骤，预检与提交共用校验入口。
5. 统一用 `msgService.success/fail`，列表返回 `{ total, data }`。
6. DTO 补 Swagger 和校验；Entity 补 comment；新状态值先加 enum。
7. 查询用 QueryBuilder 和参数绑定；select 带 alias；旧库缺列要兼容。
8. 权限服务端兜底，公开接口才 `@NoAuth`；uid 从 `req.body.uid` 取。
9. 日志和通知失败不阻塞主流程；日志参数脱敏、限长。
10. 验证至少跑 `npm run build`；涉及接口改动时说明接口路径、请求参数和验证方式。
11. 汇报只写结论、改动点、验证、遗留问题，不贴完整代码、完整 diff 或完整日志。

## 11. 禁止事项

- 不要把这些习惯套到其他项目。
- 不要改成 DDD、强泛型、Repository 抽象化等“看起来更高级”的新架构。
- 不要新增响应字段、修改错误码、替换日志表或绕开现有权限口径。
- 不要默认全列查询已知可能缺列的实体。
- 不要改 `.env`、生产配置、密钥；不要执行 SQL；不要提交 Git。
