/// Созданы только для этих тестов и нигде больше не используются. macOS не
/// принимает сертификаты дольше 825 дней, если они выпущены после июня 2019.
const testCertificate = '''
-----BEGIN CERTIFICATE-----
MIIB1zCCAX2gAwIBAgIUKNJ77YwLLmWdRbrLq8LNcvOppZcwCgYIKoZIzj0EAwIw
IjEgMB4GA1UEAwwXcGVyaW1ldHIgc3ludGhldGljIHRlc3QwIBcNMTkwNjAxMDAw
MDAwWhgPMjEyNjAxMDEwMDAwMDBaMCIxIDAeBgNVBAMMF3BlcmltZXRyIHN5bnRo
ZXRpYyB0ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE9XSdH7mszTAbKieu
mS24yeEXoHOKJSH5CWTqZ0WtbobYOLAIEz1rLJHpCw/S8j4bzmBpZB3g+8BRFeYg
iIHXP6OBjjCBizAdBgNVHQ4EFgQU/3q6ZOUtgfUdJw/m0vlCf5wsnPkwHwYDVR0j
BBgwFoAU/3q6ZOUtgfUdJw/m0vlCf5wsnPkwDwYDVR0TAQH/BAUwAwEB/zAjBgNV
HREEHDAahwR/AAABghJwLTEyMy5leGFtcGxlLnRlc3QwEwYDVR0lBAwwCgYIKwYB
BQUHAwEwCgYIKoZIzj0EAwIDSAAwRQIhAP6NR/CA8q1fqafzEqt9x3JH1Q2FnlUX
+TR50Bd7slqDAiAHs//MevOXN2rT7gtGj2pews6FyzP76koEz85kcD6a2Q==
-----END CERTIFICATE-----
''';
const testKey = '''
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgE1lPmc0p3v/6UVLB
tmFNkm8/EQFnMoV25F7FxL3wML2hRANCAAT1dJ0fuazNMBsqJ66ZLbjJ4Regc4ol
IfkJZOpnRa1uhtg4sAgTPWsskekLD9LyPhvOYGlkHeD7wFEV5iCIgdc/
-----END PRIVATE KEY-----
''';
