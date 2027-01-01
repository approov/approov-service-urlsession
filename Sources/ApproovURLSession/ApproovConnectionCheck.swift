// MIT License
//
// Copyright (c) 2016-present, Critical Blue Ltd.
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

import Foundation
import CommonCrypto

/// Checks a TLS connection. The operating system must trust it, and its certificate chain must match the pins
/// of the host. The caller checks first that Approov protection is on.
enum ApproovConnectionCheck {
    // constants to provide the SPKI headers for the public key hashes
    struct Constants {
        static let rsa2048SPKIHeader:[UInt8] = [
            0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x01, 0x0f, 0x00
        ]
        static let rsa3072SPKIHeader:[UInt8] = [
            0x30, 0x82, 0x01, 0xa2, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x01, 0x8f, 0x00
        ]
        static let rsa4096SPKIHeader:[UInt8]  = [
            0x30, 0x82, 0x02, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
            0x00, 0x03, 0x82, 0x02, 0x0f, 0x00
        ]
        static let ecdsaSecp256r1SPKIHeader:[UInt8]  = [
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
            0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
        ]
        static let ecdsaSecp384r1SPKIHeader:[UInt8]  = [
            0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04,
            0x00, 0x22, 0x03, 0x62, 0x00
        ]
    }
    
    // the PKI queue to manage serial access to the PKI initialization
    private static let pkiQueue = DispatchQueue(label: "ApproovService.pki", qos: .userInitiated)
    
    // SPKI headers for both RSA and ECC
    private static var spkiHeaders = [String:[Int:Data]]()
    
    // Indicates if the SPKI headers have been initialized
    private static var isInitialized = false
    
    /**
     * Initialize the SPKI dictionary.
     */
    private static func initializeSPKI() {
        pkiQueue.sync {
            if !isInitialized {
                var rsaDict = [Int:Data]()
                rsaDict[2048] = Data(Constants.rsa2048SPKIHeader)
                rsaDict[3072] = Data(Constants.rsa3072SPKIHeader)
                rsaDict[4096] = Data(Constants.rsa4096SPKIHeader)
                var eccDict = [Int:Data]()
                eccDict[256] = Data(Constants.ecdsaSecp256r1SPKIHeader)
                eccDict[384] = Data(Constants.ecdsaSecp384r1SPKIHeader)
                spkiHeaders[kSecAttrKeyTypeRSA as String] = rsaDict
                spkiHeaders[kSecAttrKeyTypeECSECPrimeRandom as String] = eccDict
                isInitialized = true
            }
        }
    }
    
    // guards the hosts that a warning of OS trust was logged for, with the pins at that time
    private static let warningLock = NSLock()
    private static var osTrustWarnings: Set<String> = []
    private static var osTrustPins: [String: [String]] = [:]

    /**
     * Decides if a connection is accepted. A connection that is not accepted is logged as an error.
     *
     * @param space is the protection space of the server trust challenge
     * @return the trust to accept the connection with, or nil if it must be refused
     */
    static func acceptedTrust(of space: URLProtectionSpace) -> SecTrust? {
        // check we have a server trust, ignore any other challenges
        guard let serverTrust = space.serverTrust else {
            return nil
        }
        initializeSPKI()
        do {
            return try check(serverTrust, host: space.host, port: space.port) ? serverTrust : nil
        } catch {
            ApproovService.log(.error, "ApproovService: connection check: \(error.localizedDescription)")
            return nil
        }
    }

    /**
     * Decides if a connection is accepted, for a transport that gives the certificates and does not check them itself.
     * While Approov protection is off, only the trust of the operating system counts. A connection that is not
     * accepted is logged as an error.
     *
     * @param chain is the DER form of each certificate, in the order that the server sent them
     * @param host is the host of the connection
     * @param port is the port of the connection
     * @return true if the connection is accepted
     */
    static func accepts(chain: [Data], host: String, port: Int) -> Bool {
        initializeSPKI()
        do {
            let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            var created: SecTrust?
            guard !chain.isEmpty, certificates.count == chain.count,
                  SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, host as CFString), &created) == errSecSuccess,
                  let trust = created else {
                throw ApproovError.pinningError(message: "Error reading the certificates of host \(host)")
            }
            if ApproovService.isApproovEnabled() {
                guard try check(trust, host: host, port: port) else {
                    return false
                }
            } else {
                try evaluate(trust, host: host)
            }
            // the accepted chain must be for the certificate whose key the server has
            guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  SecCertificateCopyData(leaf) as Data == chain[0] else {
                throw ApproovError.pinningError(message: "Error matching the certificate of host \(host)")
            }
            return true
        } catch {
            ApproovService.log(.error, "ApproovService: connection check: \(error.localizedDescription)")
            return false
        }
    }

    #if DEBUG
    // root certificates that count as trusted by the operating system at a fixed date, for tests; a release build
    // does not have this
    struct TestAnchors {
        let certificates: [Data]
        let date: Date
    }
    static var testAnchors: TestAnchors?
    #endif

    // throws if the operating system does not trust the connection
    private static func evaluate(_ trust: SecTrust, host: String) throws {
        #if DEBUG
        if let testAnchors {
            let certificates = testAnchors.certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            SecTrustSetAnchorCertificates(trust, certificates as CFArray)
            SecTrustSetVerifyDate(trust, testAnchors.date as CFDate)
        }
        #endif
        if !SecTrustEvaluateWithError(trust, nil) {
            throw ApproovError.pinningError(message: "Error during Certificate Trust Evaluation for host \(host)")
        }
    }

    /**
     * Gets the Subject Public Key Info (SPKI) header depending on a public key's type and size.
     *
     * @param publlcKey is the public key of the certificate
     * @return the public key SPKI header, or nil if there was a problem
     */
    private static func publicKeyInfoHeaderForKey(publicKey: SecKey) -> Data? {
        guard let publicKeyAttributes = SecKeyCopyAttributes(publicKey) else {
            return nil
        }
        if let keyType = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeyType as String) {
            if let keyLength = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeySizeInBits as String) {
                // find the header
                if let spkiHeader:Data = spkiHeaders[keyType as! String]?[keyLength as! Int] {
                    return spkiHeader
                }
            }
        }
        return nil
    }
    
    /**
     * Gets a certificate's subject public key info (SPKI).
     *
     *@param certificate is the one being analyzed
     *@return certificate data with the appropriate SPKI header, or nil if there was a problem
     */
    private static func publicKeyInfoOfCertificate(certificate: SecCertificate) -> Data? {
        guard let publicKey = SecCertificateCopyKey(certificate) else {
            return nil
        }
        
        // get the SPKI header depending on the public key's type and size
        guard var spkiData = publicKeyInfoHeaderForKey(publicKey: publicKey) else {
            return nil
        }
        
        // combine the public key header and the public key data to form the public key info
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            return nil
        }
        spkiData.append(publicKeyData as Data)
        return spkiData
    }
    
    /**
     * SHA256 of given input bytes.
     *
     * @param data is the input data
     * @return the hash data
     */
    private static func sha256(data: Data) -> Data {
        var hash = [UInt8](repeating: 0,  count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
    
    /**
     * Checks a connection against the trust of the operating system and then the pins.
     *
     * @param serverTrust is the trust of the connection
     * @param host is the host of the connection
     * @param port is the port of the connection
     * @return true if the connection is accepted, or false if no pin matches
     * @throws ApproovError if the operating system does not trust the connection
     */
    private static func check(_ serverTrust: SecTrust, host: String, port: Int) throws -> Bool {
        // check the validity of the server cert
        try evaluate(serverTrust, host: host)

        // an excluded host relies on OS trust
        if ApproovService.isExcludedConnection(host: host, port: port) {
            ApproovService.log(.debug, "ApproovService: pin verification \(host) excluded")
            return true
        }

        // the connection relies on OS trust while the pins cannot be read
        guard let approovPins = ApproovPins.current() else {
            ApproovService.log(.error, "ApproovService: pin verification: pins cannot be read, so the connection to \(host) relies on OS trust")
            return true
        }

        // the pins for the host, looked up without regard to case or a trailing dot; a host that is not
        // listed is not pinned
        let wanted = ApproovService.normalisedHost(host)
        var listed = false
        var pinsForHost: [String] = []
        for (key, pins) in approovPins where key != "*" && ApproovService.normalisedHost(key) == wanted {
            listed = true
            pinsForHost.append(contentsOf: pins)
        }
        if !listed {
            ApproovService.log(.debug, "ApproovService: pin verification \(host) unpinned")
            return true
        }
        if pinsForHost.isEmpty {
            // no pins of its own, so the Managed Trust Roots apply, and with none of those either the
            // connection relies on OS trust
            pinsForHost = approovPins["*"] ?? []
            if pinsForHost.isEmpty {
                warnOfOSTrust(host: wanted, pins: approovPins)
                return true
            }
        }

        // iterate over the certificate chain
        guard let certificates = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate] else {
            throw ApproovError.pinningError(message: "Error getting the certificate chain for host \(host)")
        }
        for serverCert in certificates {
            // get the subject public key info from the certificate
            if let publicKeyInfo = publicKeyInfoOfCertificate(certificate: serverCert) {
                // compute the SHA-256 hash of the public key info and base64 encode to create the pin value
                let publicKeyHash = sha256(data: publicKeyInfo)
                let publicKeyHashBase64 = String(data:publicKeyHash.base64EncodedData(), encoding: .utf8)
                
                // see if we have a match on a pin for this certificate in the chain
                for pin in pinsForHost {
                    if publicKeyHashBase64 == pin {
                        ApproovService.log(.debug, "ApproovService: matched pin \(pin) for \(host) from \(pinsForHost.count) pins")
                        return true
                    }
                }
            }
            else {
                ApproovService.log(.info, "ApproovService: skipping unsupported certificate type")
            }
        }
        
        // not accepted if no match in current set of pins from Approov SDK and certificate chain seen during the TLS handshake
        ApproovService.log(.error, "ApproovService: pin verification failed for \(host) with no match for \(pinsForHost.count) pins")
        return false
    }

    // logs once per host and pin set that a listed host with no pins and no Managed Trust Roots relies on
    // OS trust, naming the host and never a pin
    private static func warnOfOSTrust(host: String, pins: [String: [String]]) {
        warningLock.lock()
        if osTrustPins != pins {
            osTrustPins = pins
            osTrustWarnings.removeAll()
        }
        let first = osTrustWarnings.insert(host).inserted
        warningLock.unlock()
        if first {
            ApproovService.log(.warning, "ApproovService: pin verification \(host) has no pins and no Managed Trust Roots, so its connections rely on OS trust")
        }
    }

    // forgets the warnings, for tests
    static func resetForTesting() {
        warningLock.lock()
        osTrustWarnings.removeAll()
        osTrustPins = [:]
        warningLock.unlock()
        #if DEBUG
        testAnchors = nil
        #endif
    }
}
