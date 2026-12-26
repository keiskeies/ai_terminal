#ifndef SECURITY_UTIL_H_
#define SECURITY_UTIL_H_

#include <cstdint>
#include <string>
#include <vector>

// Windows DPAPI 安全工具（不依赖 Flutter 头文件）
// 主密钥用 CryptProtectData 加密后存文件，绑定当前 Windows 用户账户
// 换用户或换机器无法解密。
//
// 失败时返回 false 并通过 error 给出诊断；调用方必须向上层报告错误，
// 不得回退到任何弱随机/固定密钥。

// 从 DPAPI 保护的文件读取或生成 32 字节主密钥（不存在时用 CSPRNG 生成）。
// 文件存在但无法解密（损坏/换了用户）时返回 false，不重新生成。
bool GetOrCreateMasterKey(std::vector<uint8_t>* out, std::string* error);

#endif  // SECURITY_UTIL_H_
