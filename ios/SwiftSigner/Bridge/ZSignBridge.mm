#import "ZSignBridge.h"

#include "common.h"
#include "bundle.h"
#include "openssl.h"

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/provider.h>
#include <openssl/x509.h>
#include <time.h>

static NSString * const kZSignErrorDomain = @"com.swiftsigner.zsign";

@implementation ZSignP12Info
@end

@implementation ZSignBridge

#pragma mark - 内部辅助方法

/// 确保 OpenSSL 3.x 默认与 legacy 算法提供者均已加载（兼容 RC2-40-CBC 加密的传统苹果 P12）
+ (void)ensureOpenSSLProvidersLoaded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
        OSSL_PROVIDER_load(NULL, "default");
        OSSL_PROVIDER_load(NULL, "legacy");
#endif
    });
}

/// 将 OpenSSL ASN1_TIME 精确转换为 UTC NSDate
+ (nullable NSDate *)dateFromASN1Time:(const ASN1_TIME *)asn1Time {
    if (asn1Time == NULL) {
        return nil;
    }
    struct tm timeInfo;
    memset(&timeInfo, 0, sizeof(timeInfo));
    if (ASN1_TIME_to_tm(asn1Time, &timeInfo) != 1) {
        return nil;
    }
    time_t timestamp = timegm(&timeInfo);
    if (timestamp == (time_t)-1) {
        return nil;
    }
    return [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)timestamp];
}

/// 提取 X509 主题中的 Common Name (CN)
+ (NSString *)subjectCNFromCert:(X509 *)cert {
    if (cert == NULL) {
        return @"";
    }
    X509_NAME *subjectName = X509_get_subject_name(cert);
    if (subjectName == NULL) {
        return @"";
    }
    int idx = X509_NAME_get_index_by_NID(subjectName, NID_commonName, -1);
    if (idx < 0) {
        return @"";
    }
    X509_NAME_ENTRY *entry = X509_NAME_get_entry(subjectName, idx);
    if (entry == NULL) {
        return @"";
    }
    ASN1_STRING *asn1Data = X509_NAME_ENTRY_get_data(entry);
    if (asn1Data == NULL) {
        return @"";
    }
    unsigned char *utf8 = NULL;
    int len = ASN1_STRING_to_UTF8(&utf8, asn1Data);
    if (len < 0 || utf8 == NULL) {
        return @"";
    }
    NSString *result = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)len encoding:NSUTF8StringEncoding] ?: @"";
    OPENSSL_free(utf8);
    return result;
}

/// 提取 X509 序列号十六进制字符串
+ (NSString *)serialHexFromCert:(X509 *)cert {
    if (cert == NULL) {
        return @"";
    }
    ASN1_INTEGER *serial = X509_get_serialNumber(cert);
    if (serial == NULL) {
        return @"";
    }
    BIGNUM *bn = ASN1_INTEGER_to_BN(serial, NULL);
    if (bn == NULL) {
        return @"";
    }
    char *hex = BN_bn2hex(bn);
    BN_free(bn);
    if (hex == NULL) {
        return @"";
    }
    NSString *result = [NSString stringWithUTF8String:hex] ?: @"";
    OPENSSL_free(hex);
    return result;
}

/// 构造统一中文 NSError
+ (NSError *)makeErrorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:kZSignErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// 将 zsign 底层英文报错映射为友好的中文错误说明
+ (NSString *)localizedZSignError:(const std::string &)rawError fallback:(NSString *)fallback {
    if (rawError.empty()) {
        return fallback;
    }
    NSString *raw = [NSString stringWithUTF8String:rawError.c_str()] ?: fallback;
    if ([raw containsString:@"Can't load p12 or private key"]) {
        return @"无法加载 P12 证书或私钥，请核对证书密码是否正确。";
    }
    if ([raw containsString:@"Can't find paired certificate and private key"]) {
        return @"P12 证书与描述文件（.mobileprovision）不匹配，请确认两者属于同一套签名凭据。";
    }
    if ([raw containsString:@"Can't find provision file"]) {
        return @"未找到有效的描述文件（.mobileprovision）。";
    }
    if ([raw containsString:@"Can't find TeamId"]) {
        return @"描述文件中缺少 TeamIdentifier，文件可能已损坏。";
    }
    if ([raw containsString:@"Can't find app folder"]) {
        return @"未能在安装包中找到有效的 .app 目录。";
    }
    if ([raw containsString:@"Invalid mach-o"] || [raw containsString:@"Invalid dylib"]) {
        return [NSString stringWithFormat:@"二进制格式校验失败：%@", raw];
    }
    return [NSString stringWithFormat:@"%@（%@）", fallback, raw];
}

#pragma mark - 公开签名接口

+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleID:(nullable NSString *)bundleID
           bundleName:(nullable NSString *)bundleName
        bundleVersion:(nullable NSString *)bundleVersion
            dylibPath:(nullable NSString *)dylibPath
                error:(NSError * _Nullable * _Nullable)error {
    return [self signAppAtPath:appPath
                       p12Path:p12Path
                   p12Password:password
                 provisionPath:provisionPath
                      bundleID:bundleID
                    bundleName:bundleName
                 bundleVersion:bundleVersion
                     dylibPath:dylibPath
                removeWatchApp:NO
              removeExtensions:NO
             enableFileSharing:NO
                    weakInject:YES
              entitlementsPath:nil
        extensionProvisionPath:nil
     extensionEntitlementsPath:nil
                         error:error];
}

+ (BOOL)signAppAtPath:(NSString *)appPath
              p12Path:(NSString *)p12Path
          p12Password:(NSString *)password
        provisionPath:(NSString *)provisionPath
             bundleID:(nullable NSString *)bundleID
           bundleName:(nullable NSString *)bundleName
        bundleVersion:(nullable NSString *)bundleVersion
            dylibPath:(nullable NSString *)dylibPath
       removeWatchApp:(BOOL)removeWatchApp
     removeExtensions:(BOOL)removeExtensions
    enableFileSharing:(BOOL)enableFileSharing
           weakInject:(BOOL)weakInject
     entitlementsPath:(nullable NSString *)entitlementsPath
extensionProvisionPath:(nullable NSString *)extensionProvisionPath
extensionEntitlementsPath:(nullable NSString *)extensionEntitlementsPath
                error:(NSError * _Nullable * _Nullable)error {
    [self ensureOpenSSLProvidersLoaded];

    // 使用互斥锁串行化调用，确保底层全局日志与 OpenSSL 错误栈线程安全
    static dispatch_semaphore_t signLock;
    static dispatch_once_t lockToken;
    dispatch_once(&lockToken, ^{
        signLock = dispatch_semaphore_create(1);
    });

    dispatch_semaphore_wait(signLock, DISPATCH_TIME_FOREVER);
    @try {
        ZLog::ClearLastError();
        ERR_clear_error();

        std::string strAppPath = appPath.UTF8String ? appPath.UTF8String : "";
        std::string strP12Path = p12Path.UTF8String ? p12Path.UTF8String : "";
        std::string strPassword = password.UTF8String ? password.UTF8String : "";
        std::string strProvPath = provisionPath.UTF8String ? provisionPath.UTF8String : "";
        std::string strBundleID = (bundleID.length > 0 && bundleID.UTF8String) ? bundleID.UTF8String : "";
        std::string strBundleName = (bundleName.length > 0 && bundleName.UTF8String) ? bundleName.UTF8String : "";
        std::string strBundleVer = (bundleVersion.length > 0 && bundleVersion.UTF8String) ? bundleVersion.UTF8String : "";

        if (strAppPath.empty() || !ZFile::IsFolder(strAppPath.c_str())) {
            if (error) {
                *error = [self makeErrorWithCode:1001 message:@"待签名的 .app 目录不存在或路径无效。"];
            }
            return NO;
        }

        std::vector<std::string> arrDylibs;
        if (dylibPath.length > 0 && dylibPath.UTF8String) {
            std::string strDylib = dylibPath.UTF8String;
            if (!ZFile::IsFileExists(strDylib.c_str())) {
                if (error) {
                    *error = [self makeErrorWithCode:1002 message:@"指定的注入动态库（dylib）文件不存在。"];
                }
                return NO;
            }
            // 预检 Mach-O / Fat 二进制魔数（0xfeedfacf / 0xfeedface / 0xcafebabe 等）
            NSData *headerData = [NSData dataWithContentsOfFile:dylibPath options:NSDataReadingMappedIfSafe error:nil];
            BOOL validMachO = NO;
            if (headerData.length >= 4) {
                uint32_t magic = 0;
                memcpy(&magic, headerData.bytes, sizeof(uint32_t));
                validMachO = (magic == 0xfeedfacf || magic == 0xcffaedfe ||
                              magic == 0xfeedface || magic == 0xcefaedfe ||
                              magic == 0xcafebabe || magic == 0xbebafeca ||
                              magic == 0xcafebabf || magic == 0xbfbafeca);
            }
            if (!validMachO) {
                if (error) {
                    *error = [self makeErrorWithCode:1003 message:@"待注入的动态库不是合法的 Mach-O 二进制格式。"];
                }
                return NO;
            }
            arrDylibs.push_back(strDylib);
        }

        // 主包始终在首位。ZSignAsset 持有 OpenSSL 裸指针，直接在列表中构造，避免拷贝。
        std::list<ZSignAsset> assets(1);
        bool inited = assets.front().Init(
            "",             // strCertFile（使用 p12 时留空）
            strP12Path,     // strPKeyFile（直接传入 .p12 路径）
            strProvPath,    // strProvFile
            entitlementsPath.UTF8String ?: "",  // 未指定时从描述文件提取
            strPassword,    // strPassword
            false,          // bAdhoc
            true,           // bSHA256Only（iOS 12+ 标准 SHA-256 签名）
            false           // bSingleBinary
        );

        if (inited && extensionProvisionPath.length > 0) {
            assets.emplace_back();
            inited = assets.back().Init("", strP12Path, extensionProvisionPath.UTF8String,
                                        extensionEntitlementsPath.UTF8String ?: "", strPassword, false, true, false);
            if (inited && extensionEntitlementsPath.length > 0) {
                // zsign 逐个按 Bundle ID 匹配签名资产。使用展开后的签名 ID 做匹配，保留原始 CMS 数据。
                for (auto &asset : assets) {
                    jvalue entitlements;
                    if (!entitlements.read_plist(asset.m_strEntitleData)) {
                        inited = false;
                        break;
                    }
                    asset.m_strApplicationId = entitlements["application-identifier"].as_cstr();
                    if (asset.m_strApplicationId.empty() || asset.m_strApplicationId.find('*') != std::string::npos) {
                        inited = false;
                        break;
                    }
                }
            }
        }

        if (!inited) {
            std::string lastErr = ZLog::GetLastError();
            for (auto &asset : assets) asset.Free();
            if (error) {
                NSString *msg = [self localizedZSignError:lastErr fallback:@"初始化签名证书凭据失败"];
                *error = [self makeErrorWithCode:1004 message:msg];
            }
            return NO;
        }

        ZBundle bundle;
        bundle.m_bRemoveWatchApp = removeWatchApp ? true : false;
        bundle.m_bRemoveExtensions = removeExtensions ? true : false;
        bundle.m_bEnableDocuments = enableFileSharing ? true : false;
        bundle.m_bRemoveUISupportedDevices = true;

        std::vector<std::string> arrRemoveDylibs;
        auto sign = [&](auto *credentials) {
            return bundle.SignFolder(credentials, strAppPath, strBundleID, strBundleVer, strBundleName,
                                     arrDylibs, arrRemoveDylibs, true, weakInject, false, false);
        };
        bool signedOK = assets.size() == 1 ? sign(&assets.front()) : sign(&assets);

        std::string signErr = ZLog::GetLastError();
        for (auto &asset : assets) asset.Free();

        if (!signedOK) {
            if (error) {
                NSString *msg = [self localizedZSignError:signErr fallback:@"执行 zsign 重签名失败"];
                *error = [self makeErrorWithCode:1005 message:msg];
            }
            return NO;
        }

        return YES;
    } @finally {
        dispatch_semaphore_signal(signLock);
    }
}

#pragma mark - P12 证书解析接口

+ (nullable NSDate *)extractP12ExpirationDate:(NSString *)p12Path
                                     password:(NSString *)password
                                        error:(NSError * _Nullable * _Nullable)error {
    NSData *data = [NSData dataWithContentsOfFile:p12Path];
    if (data.length == 0) {
        if (error) {
            *error = [self makeErrorWithCode:2001 message:@"无法读取本地 P12 证书文件。"];
        }
        return nil;
    }
    ZSignP12Info *info = [self inspectP12Data:data password:password error:error];
    return info.notAfter;
}

+ (nullable ZSignP12Info *)inspectP12Data:(NSData *)p12Data
                                 password:(NSString *)password
                                    error:(NSError * _Nullable * _Nullable)error {
    [self ensureOpenSSLProvidersLoaded];
    ERR_clear_error();

    if (p12Data.length == 0) {
        if (error) {
            *error = [self makeErrorWithCode:2002 message:@"P12 证书数据为空，请重新选择文件。"];
        }
        return nil;
    }

    BIO *bio = BIO_new_mem_buf(p12Data.bytes, (int)p12Data.length);
    if (bio == NULL) {
        if (error) {
            *error = [self makeErrorWithCode:2003 message:@"初始化 OpenSSL 内存缓冲区失败。"];
        }
        return nil;
    }

    PKCS12 *p12 = d2i_PKCS12_bio(bio, NULL);
    BIO_free(bio);
    if (p12 == NULL) {
        ERR_clear_error();
        if (error) {
            *error = [self makeErrorWithCode:2004 message:@"文件格式无效，并非标准的 PKCS#12 (.p12) 证书。"];
        }
        return nil;
    }

    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *caCerts = NULL;
    const char *cPassword = password ? password.UTF8String : "";

    int parseOK = PKCS12_parse(p12, cPassword, &pkey, &cert, &caCerts);
    // 兼容空密码与 NULL 密码两种导出约定
    if (parseOK != 1 && password.length == 0) {
        ERR_clear_error();
        parseOK = PKCS12_parse(p12, NULL, &pkey, &cert, &caCerts);
    }
    PKCS12_free(p12);

    if (parseOK != 1 || cert == NULL || pkey == NULL) {
        unsigned long sslErr = ERR_peek_last_error();
        ERR_clear_error();
        if (pkey) EVP_PKEY_free(pkey);
        if (cert) X509_free(cert);
        if (caCerts) sk_X509_pop_free(caCerts, X509_free);

        if (error) {
            if (ERR_GET_REASON(sslErr) == PKCS12_R_MAC_VERIFY_FAILURE) {
                *error = [self makeErrorWithCode:2005 message:@"P12 证书密码错误，请重新核对。"];
            } else {
                *error = [self makeErrorWithCode:2006 message:@"无法解密 P12 证书，请检查密码是否正确或证书是否包含私钥。"];
            }
        }
        return nil;
    }

    NSDate *notBefore = [self dateFromASN1Time:X509_get0_notBefore(cert)] ?: [NSDate date];
    NSDate *notAfter = [self dateFromASN1Time:X509_get0_notAfter(cert)];
    NSString *subjectCN = [self subjectCNFromCert:cert];
    NSString *serialHex = [self serialHexFromCert:cert];
    unsigned char *der = nullptr;
    int derLength = i2d_X509(cert, &der);
    NSData *certificateDER = derLength > 0 ? [NSData dataWithBytes:der length:(NSUInteger)derLength] : nil;
    OPENSSL_free(der);

    EVP_PKEY_free(pkey);
    X509_free(cert);
    if (caCerts) {
        sk_X509_pop_free(caCerts, X509_free);
    }

    if (notAfter == nil) {
        if (error) {
            *error = [self makeErrorWithCode:2007 message:@"无法从 P12 证书中解析有效的过期时间（X.509 NotAfter）。"];
        }
        return nil;
    }

    if (!certificateDER) {
        if (error) {
            *error = [self makeErrorWithCode:2008 message:@"读取 P12 签名证书失败。"];
        }
        return nil;
    }

    ZSignP12Info *info = [[ZSignP12Info alloc] init];
    info.subjectCN = subjectCN;
    info.serialNumber = serialHex;
    info.notBefore = notBefore;
    info.notAfter = notAfter;
    info.certificateDER = certificateDER;
    return info;
}

@end
