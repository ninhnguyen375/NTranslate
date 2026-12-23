import Foundation

@main
struct PhoneCompanionCheck {
    static func main() throws {
        let page = PhoneStudyPage.html
        assert(page.contains("chooseBackend"))
        assert(page.contains("studyAddIns:"))
        assert(page.contains("crypto.randomUUID()"))
        assert(page.contains("backendURL(backend, '/api/audio?'"))
        assert(page.contains("Result may already be saved"))
        assert(!page.contains("player.src = '/api/audio?"))
        let worker = PhoneStudyWorker.script
        assert(worker.contains("if (!response.ok) throw"))
        assert(worker.contains("cache.match(event.request)"))
        assert(worker.contains("url.pathname !== '/'"))
        assert(worker.contains("url.origin !== self.location.origin"))
        print("phone-companion-check: shell fallback, scoped caching, endpoint routing passed")
    }
}
