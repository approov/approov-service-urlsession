// MIT License
//
// Copyright (c) 2026-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation

/// Certificates and a key for the test server only. The root signs the intermediate, which signs the certificates of the
/// server.
enum Fixture {
    static let rootPin = "RJgxCKwg3VivOZEHuZqhL8FLdo/GppCbOSScL0tgWMo="
    static let intermediatePin = "5NfugsaLJfOQ1yL6Mv46riCy5BLwDZnAlSXKfZIwEHM="
    static let pin = "TUiFYXph7IzftGI/ZUaFxlvnJlaiTpLx3NOJ/tLh7c0="
    // a date in the validity period of each certificate, 2027-06-01
    static let date = Date(timeIntervalSince1970: 1_811_808_000)
    static let root = """
    -----BEGIN CERTIFICATE-----
    MIIBbjCCAROgAwIBAgIJAMIlK+SJ8mELMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMM
    D0xvY2FsIFRlc3QgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgyMzM1MDVa
    MBoxGDAWBgNVBAMMD0xvY2FsIFRlc3QgUm9vdDBZMBMGByqGSM49AgEGCCqGSM49
    AwEHA0IABLxVaDlGAh1NIduMY6J9fDpW0wr8A+tP7gxHCRR2jxImN6FpdHmvs7n+
    AH6+ytX01EGmzk/XuZcwLk+HIAl+rnCjQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYD
    VR0PAQH/BAQDAgEGMB0GA1UdDgQWBBTg6xvXOnRnR/SK93eGPdgHfr+oVDAKBggq
    hkjOPQQDAgNJADBGAiEAya1emfAJhmbPDfWnd7N6sRA/zyvPr/XaDzzZS1lgvqUC
    IQDRxOI3mg7KscYilYPcLT7zQkElFvieeIfqloK7vQyk0g==
    -----END CERTIFICATE-----
    """
    static let other = """
    -----BEGIN CERTIFICATE-----
    MIIBeTCCAR+gAwIBAgIJALtkXkwxRETKMAoGCCqGSM49BAMCMCAxHjAcBgNVBAMM
    FUxvY2FsIFRlc3QgT3RoZXIgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgy
    MzM1MDVaMCAxHjAcBgNVBAMMFUxvY2FsIFRlc3QgT3RoZXIgUm9vdDBZMBMGByqG
    SM49AgEGCCqGSM49AwEHA0IABNDtHFrJIHZzyZnHeVXXnB5yyDvJkmopUAH1ctMU
    MzXfOLBY+e7eza1Ja986Vdk0TPUktkqiayYyAmWFqrRqmpyjQjBAMA8GA1UdEwEB
    /wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBQoewbxG7DHQb2hbPpE
    imhWqGSpaDAKBggqhkjOPQQDAgNIADBFAiEA1GmJvnqN85N8Rdb3RQZEKVYXeoND
    aI4Tn+mT+mhxdLICIAvq3IaDhUSwTDet3F2VCo/mRePW5yvwyU6cpfbKAIGL
    -----END CERTIFICATE-----
    """
    static let intermediate = """
    -----BEGIN CERTIFICATE-----
    MIIBdTCCARugAwIBAgIJAJ+7CawalwgaMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMM
    D0xvY2FsIFRlc3QgUm9vdDAeFw0yNjEyMzEyMzM1MDVaFw0zNjEyMjgyMzM1MDVa
    MCIxIDAeBgNVBAMMF0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMFkwEwYHKoZIzj0C
    AQYIKoZIzj0DAQcDQgAEvJyelxKlmQbgWBE3oo6LMnXPoj7Kgw0MsMvgz4zdgEKv
    ZLTEIOlfFYMPaP8UlOHjwU/6OHs3LrtUCwrx75EcqqNCMEAwDwYDVR0TAQH/BAUw
    AwEB/zAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYEFDX+eCC6TwETdUjgjtIQXD9Z
    ipABMAoGCCqGSM49BAMCA0gAMEUCIQDgQo1l5i2scRpua4jmVdt6QpKwsaZXAURh
    qmE6vZl61AIgWeffckdrC9hkjKCpoptzCNMF1FNgaAz/OJWDA2S3YHA=
    -----END CERTIFICATE-----
    """
    static let good = """
    -----BEGIN CERTIFICATE-----
    MIIBfjCCASSgAwIBAgIJAI/B2VsFT5vHMAoGCCqGSM49BAMCMCIxIDAeBgNVBAMM
    F0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMB4XDTI2MTIzMTIzMzUwNVoXDTI3MTIz
    MTIzMzUwNVowGjEYMBYGA1UEAwwPTG9jYWwgVGVzdCBPbmx5MFkwEwYHKoZIzj0C
    AQYIKoZIzj0DAQcDQgAEatnb3SdCI/71e8s1sAzYoodmkDDSk13C7p9yEiuo+S/2
    tjBsC2OKunTnJGB2pWfImOCSu5+xTU2YiS0Vh7XaNaNLMEkwDAYDVR0TAQH/BAIw
    ADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwFAYDVR0RBA0w
    C4IJbG9jYWxob3N0MAoGCCqGSM49BAMCA0gAMEUCIQCwIeQnYBGGWZoqS4Kzo4YQ
    gBHscWIBmi+INCj/j6j6xQIgN1kM+X4SPtfEX71ARxyjGk/fyWUqK2IDcd/GBejR
    G3M=
    -----END CERTIFICATE-----
    """
    static let wrong = """
    -----BEGIN CERTIFICATE-----
    MIIBgTCCASigAwIBAgIJAI/B2VsFT5vIMAoGCCqGSM49BAMCMCIxIDAeBgNVBAMM
    F0xvY2FsIFRlc3QgSW50ZXJtZWRpYXRlMB4XDTI2MTIzMTIzMzUwNVoXDTI3MTIz
    MTIzMzUwNVowGjEYMBYGA1UEAwwPTG9jYWwgVGVzdCBPbmx5MFkwEwYHKoZIzj0C
    AQYIKoZIzj0DAQcDQgAEatnb3SdCI/71e8s1sAzYoodmkDDSk13C7p9yEiuo+S/2
    tjBsC2OKunTnJGB2pWfImOCSu5+xTU2YiS0Vh7XaNaNPME0wDAYDVR0TAQH/BAIw
    ADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwGAYDVR0RBBEw
    D4INb3RoZXIuaW52YWxpZDAKBggqhkjOPQQDAgNHADBEAiBTkP5Kd7mEmppq4S9J
    nQv97fDfIF7N1rvhyTJcGQXjTQIgD59/Sxy1Vv2qkXNVj5bM8yOH6iV2yIdtRIFg
    tzT7UlY=
    -----END CERTIFICATE-----
    """
    /// The certificate for 127.0.0.1 and ::1, and the root that signs it.
    static let address = """
    -----BEGIN CERTIFICATE-----
    MIIBjTCCATSgAwIBAgIJANBpAhvozWn/MAoGCCqGSM49BAMCMCIxIDAeBgNVBAMM
    F0xvY2FsIFRlc3QgQWRkcmVzcyBSb290MB4XDTI3MDEwMjAwMDExOVoXDTI4MDEw
    MTAwMDExOVowHTEbMBkGA1UEAwwSTG9jYWwgVGVzdCBBZGRyZXNzMFkwEwYHKoZI
    zj0CAQYIKoZIzj0DAQcDQgAEatnb3SdCI/71e8s1sAzYoodmkDDSk13C7p9yEiuo
    +S/2tjBsC2OKunTnJGB2pWfImOCSu5+xTU2YiS0Vh7XaNaNYMFYwDAYDVR0TAQH/
    BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwIQYDVR0R
    BBowGIcEfwAAAYcQAAAAAAAAAAAAAAAAAAAAATAKBggqhkjOPQQDAgNHADBEAiBb
    5TvTNdhv72S2Ne79sRPii/VaKG19LEQsw9HIXrbxmwIgatagrjcbCNGc4Vx5DvgF
    Wj7ezA8q7V84EDw+SWfNxJo=
    -----END CERTIFICATE-----
    """
    static let addressRoot = """
    -----BEGIN CERTIFICATE-----
    MIIBfTCCASOgAwIBAgIJAMdaxqKdsRYLMAoGCCqGSM49BAMCMCIxIDAeBgNVBAMM
    F0xvY2FsIFRlc3QgQWRkcmVzcyBSb290MB4XDTI3MDEwMjAwMDExOVoXDTM2MTIz
    MDAwMDExOVowIjEgMB4GA1UEAwwXTG9jYWwgVGVzdCBBZGRyZXNzIFJvb3QwWTAT
    BgcqhkjOPQIBBggqhkjOPQMBBwNCAARZ9D2JInh/mvZRTfWEUi8xFztSW/X98ChJ
    27afZSzhq12C2jFzgwnAdvWBE7zNPiCqbRQ5Oa6QACjVmYXdI2qPo0IwQDAPBgNV
    HRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4EFgQUO3DrMhjiQxTm
    U8eblyg5pRDrTZ8wCgYIKoZIzj0EAwIDSAAwRQIhAKyi0J6Ug7PPWLLHTCNlhXQ/
    kOvFL8ACsRdxap+tzjZBAiBdFngeucNYqZx/h6/lek1J49qQ+0DGN0pvni/uYRa6
    ZA==
    -----END CERTIFICATE-----
    """
    static let addressRootPin = "IxW6q8MxSxPAWSUoFx5Rg+yBJloYHnxaRp5aKnW3ht4="
    static let key = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgYAmqXNVHqdIovf7p
    nriE+SBfVCK6wfRnfPLc/BjbFqShRANCAARq2dvdJ0Ij/vV7yzWwDNiih2aQMNKT
    XcLun3ISK6j5L/a2MGwLY4q6dOckYHalZ8iY4JK7n7FNTZiJLRWHtdo1
    -----END PRIVATE KEY-----
    """
}
#endif
