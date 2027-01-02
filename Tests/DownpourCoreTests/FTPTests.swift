import XCTest
@testable import DownpourCore

/// How FTP downloads get on with servers is tested in Tests/engine/run.mjs.
final class FTPTests: XCTestCase {
    /// What servers say together with “530”.
    func testAFullServerAndAWrongPassword() {
        for full in ["530 Sorry, the maximum number of allowed clients (30) are already connected.\r\n", "530 Sorry, the maximum number clients (2) from your host are already connected.\r\n", "530-Welcome!\r\n530 Too many users, please try again later.\r\n",
                     "530 Sorry, max 10 users -- try again later\r\n", "530 Too many connections from your address\r\n", "530 Sorry, the maximum # of logins has been reached.\r\n", "530 Sorry, you may not connect more than one time.\r\n", "530 User alice already logged in\r\n",
                     "421 There are too many connected users, please try later.\r\n"] { XCTAssertTrue(FTPDownload.isFull(full), full) }
        for wrong in ["530 Login incorrect.\r\n", "530 Login or password incorrect!\r\n", "530 User cannot log in.\r\n", "530 Not logged in.\r\n", "530 Too many failed login attempts for this user\r\n", "530 Maximum login attempts exceeded\r\n",
                      "530 This user has already been blocked\r\n", "530 User hasn't been here for more than 90 days\r\n", "530 This FTP server is anonymous only.\r\n", "530 Login authentication failed\r\n", "530 Access is limited to registered users\r\n", "530 Password must have more than 8 letters, user\r\n", ""] { XCTAssertFalse(FTPDownload.isFull(wrong), wrong) }
    }
}
