import CryptoKit
import Security
import SwiftUI

@MainActor
struct AlphaOnboarding: View {
    let user: AlphaUser
    let token: String
    let chinese: Bool
    let onCompleted: (AlphaUser) -> Void
    let onUnauthorized: () -> Void
    let onBack: () -> Void

    @State private var step = Step.parent
    @State private var parent = ParentDraft()
    @State private var originalParent = ParentDraft()
    @State private var committedParent: ParentDraft?
    @State private var drafts: [ChildDraft] = []
    @State private var confirmed: [String: ChildPayload] = [:]
    @State private var preferences = SavedState()
    @State private var expecting = false
    @State private var loading = true
    @State private var loaded = false
    @State private var saving = false
    @State private var includeChildren = true
    @State private var issue: Issue?
    @State private var deleteCandidate: ChildDraft?
    @State private var confirmDeferral = false
    @State private var operation: Task<Void, Never>?
    @FocusState private var typing: Bool
    private let api = AlphaAPI()
    private let lavender = Color(red: 193 / 255, green: 160 / 255, blue: 221 / 255)
    private let progressTint = Color(red: 186 / 255, green: 148 / 255, blue: 172 / 255)

    private enum Step { case parent, children, review }

    private enum Issue: Error {
        case load, save, unconfirmed, changed, parentName, parentLimit, incomplete, delete
    }

    var body: some View {
        VStack(spacing: 0) {
            navigation
            HStack(spacing: 10) {
                Image("AlphaOnboardingMascot")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 49, height: 61)
                    .offset(x: 1, y: 11)
                    .frame(width: 44, height: 44)
                    .background(progressTint)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
                Text(heading).font(AlphaEntryStyle.bodyFont())
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 144, minHeight: 44)
                    .foregroundStyle(.white)
                    .background(lavender, in: Capsule())
                    .shadow(color: .black.opacity(0.11), radius: 7, y: 2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 24).padding(.bottom, 4)
            if step == .children { childCategory }
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    if let issue { issueCard(issue) }
                    if loading { ProgressView().padding() }
                    if loaded {
                        switch step {
                        case .parent: parentCard
                        case .children: childrenCard
                        case .review: reviewCard
                        }
                    }
                }
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 32)
            }
            if !typing {
                AlphaEntryButton(step == .review ? copy("确认", "Confirm") : copy("继续", "Continue"), busy: saving) {
                    advance()
                }
                .frame(maxWidth: 200)
                .disabled(!loaded || saving || (step == .review && includeChildren && preferences.pending != nil))
                .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 8)
                .accessibilityIdentifier("onboarding-next-btn")
            }
        }
        .foregroundStyle(AlphaEntryStyle.ink)
        .background {
            GeometryReader { bounds in
                Image("AlphaOnboardingBackdrop")
                    .resizable()
                    .scaledToFill()
                    .frame(width: bounds.size.width, height: bounds.size.height)
                    .blur(radius: 16)
                    .overlay(Color(red: 0.89, green: 0.84, blue: 0.93).opacity(0.78))
                    .overlay(.white.opacity(0.5))
                    .clipped()
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .task(id: user.id) { await load() }
        .onDisappear { operation?.cancel(); operation = nil }
        .alert(copy("删除这份孩子资料？", "Delete this child profile?"), isPresented: Binding(
            get: { deleteCandidate != nil },
            set: { if !$0 { deleteCandidate = nil } }
        ), presenting: deleteCandidate) { child in
            Button(copy("删除此资料", "Delete this profile"), role: .destructive) {
                deleteCandidate = nil
                start(fallback: .delete) { try await deleteSaved(child) }
            }
            Button(copy("取消", "Cancel"), role: .cancel) { deleteCandidate = nil }
        } message: { _ in
            Text(copy("只会删除选中的孩子资料。", "Only the selected child's profile will be deleted."))
        }
        .alert(copy("稍后补充孩子资料？", "Add child details later?"), isPresented: $confirmDeferral) {
            Button(copy("返回", "Go back"), role: .cancel) {}
            Button(copy("稍后补充", "Add later")) {
                includeChildren = false
                step = .review
                issue = nil
            }
        } message: {
            Text(copy("已保存的孩子资料会保留。", "Saved child profiles will be kept."))
        }
        .accessibilityIdentifier("simplified-onboarding")
    }

    private var navigation: some View {
        HStack(spacing: 6) {
            Button(action: back) {
                Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(copy("返回", "Back"))
            .disabled(saving)
            HStack(spacing: 8) {
                ForEach(0..<2) { index in
                    Capsule()
                        .fill(index == (step == .parent ? 0 : 1)
                              ? progressTint : Color(red: 225 / 255, green: 218 / 255, blue: 226 / 255))
                        .frame(height: 4)
                }
            }
            .accessibilityLabel(step == .parent ? copy("步骤 1，共 2 步", "Step 1 of 2")
                                : copy("步骤 2，共 2 步", "Step 2 of 2"))
            Button(copy("跳过", "Skip"), action: skip)
                .font(AlphaEntryStyle.bodyFont(size: 12))
                .foregroundStyle(AlphaEntryStyle.secondary)
                .frame(width: 44, height: 44)
                .disabled(!loaded || saving || step == .review)
                .accessibilityIdentifier("onboarding-skip")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var heading: String {
        switch step {
        case .parent: return copy("创建你的档案", "Your profile")
        case .children: return copy("创建孩子档案", "Child profiles")
        case .review: return copy("确认孩子资料", "Review profiles")
        }
    }

    private var parentCard: some View {
        card {
            Text(copy("家长资料", "Parent profile"))
                .font(AlphaEntryStyle.bodyFont(size: 18, medium: true))
                .foregroundStyle(AlphaEntryStyle.secondary)
            field(copy("称呼", "Name"), text: $parent.nickname, limit: 120)
                .accessibilityIdentifier("onboarding-parent-name")
            genderCards(copy("性别", "Gender"), selection: $parent.gender, options: [
                (.female, copy("女", "Female"), "Female"),
                (.male, copy("男", "Male"), "Male"),
                (.hidden, copy("隐藏", "Hidden"), "Hidden"),
            ], identifier: "onboarding-parent")
            Text(copy("性别选择仅保存在本机，可选隐藏。", "Gender is saved only on this device; you may keep it hidden."))
                .font(.footnote).foregroundStyle(.secondary)
            field(copy("地址（可选）", "City (optional)"), text: $parent.city, limit: 200)
        }
        .disabled(saving)
    }

    private var childrenCard: some View {
        VStack(spacing: 16) {
            let children = drafts.filter { $0.expecting == expecting }.map(\.id)
            ForEach(Array(children.enumerated()), id: \.element) { index, id in
                if let child = $drafts.first(where: { $0.wrappedValue.id == id }) {
                    childCard(child, ordinal: index + 1)
                }
            }
            Button {
                typing = false
                drafts.append(.blank(expecting: expecting))
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20))
                    .frame(width: 44, height: 44)
                    .background(Color(red: 254 / 255, green: 251 / 255, blue: 246 / 255), in: Circle())
                    .shadow(color: .black.opacity(0.25), radius: 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expecting ? copy("添加未出生孩子", "Add an expected child") : copy("添加已出生孩子", "Add a born child"))
            .accessibilityIdentifier("onboarding-add-another")
            .padding(.top, 4).padding(.bottom, 12)
        }
        .disabled(saving || preferences.pending != nil)
    }

    private var childCategory: some View {
        HStack(spacing: 4) {
            ForEach([false, true], id: \.self) { category in
                Button {
                    typing = false
                    expecting = category
                } label: {
                    Text(category ? copy("未出生", "Expecting") : copy("已出生", "Born"))
                        .font(AlphaEntryStyle.bodyFont())
                        .foregroundStyle(expecting == category ? .white : AlphaEntryStyle.ink)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(expecting == category ? lavender : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(expecting == category ? .isSelected : [])
                .accessibilityIdentifier(category ? "onboarding-expecting" : "onboarding-born")
            }
        }
        .padding(3)
        .frame(maxWidth: 276, minHeight: 48)
        .background(AlphaEntryStyle.composer, in: Capsule())
        .overlay { Capsule().strokeBorder(AlphaEntryStyle.outline) }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .disabled(!loaded || saving || preferences.pending != nil)
    }

    private func genderCards<Value: Hashable & RawRepresentable>(_ title: String, selection: Binding<Value>,
                                                                options: [(Value, String, String)], identifier: String) -> some View where Value.RawValue == String {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(AlphaEntryStyle.bodyFont(size: 12)).foregroundStyle(AlphaEntryStyle.secondary)
            HStack(spacing: 8) {
                ForEach(options, id: \.0) { option in
                    let selected = selection.wrappedValue == option.0
                    Button {
                        selection.wrappedValue = option.0
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(option.1)
                                .font(AlphaEntryStyle.bodyFont(size: 14))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Spacer(minLength: 0)
                            Image("AlphaOnboarding" + option.2)
                                .resizable()
                                .scaledToFit()
                                .frame(width: option.2 == "Female" ? 9 : (option.2 == "Male" ? 13 : 20),
                                       height: option.2 == "Hidden" ? 20 : 14)
                                .frame(width: 28, height: 28)
                                .background(lavender.opacity(0.21), in: Circle())
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        .padding(10)
                        .frame(height: 82)
                        .background(selected ? lavender.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 16))
                        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? lavender : AlphaEntryStyle.outline, lineWidth: selected ? 1.5 : 1) }
                        .contentShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier(identifier + "-gender-" + option.0.rawValue)
                }
            }
        }
    }

    private func childCard(_ child: Binding<ChildDraft>, ordinal: Int) -> some View {
        let row = child.wrappedValue
        let label = row.expecting ? copy("预产期", "Due date") : copy("出生日期", "Date of birth")
        return card {
            HStack {
                Text(row.expecting ? copy("未出生孩子 \(ordinal)", "Expected child \(ordinal)") : copy("已出生孩子 \(ordinal)", "Child \(ordinal)"))
                    .font(AlphaEntryStyle.bodyFont(size: 18, medium: true))
                    .foregroundStyle(AlphaEntryStyle.secondary)
                Spacer()
                Button(role: .destructive) {
                    if row.serverID != nil { deleteCandidate = row }
                    else { drafts.removeAll { $0.id == row.id } }
                } label: {
                    Image("AlphaOnboardingDelete")
                        .resizable().scaledToFit().frame(width: 20, height: 20)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copy("移除此孩子", "Remove this child"))
            }
            field(copy("昵称", "Nickname"), text: child.nickname, limit: 120)
            genderCards(copy("性别（可选）", "Gender (optional)"), selection: child.gender, options: [
                (.boy, copy("男孩", "Boy"), "Male"),
                (.girl, copy("女孩", "Girl"), "Female"),
                (.other, copy("不选择", "Not specified"), "Hidden"),
            ], identifier: "onboarding-child-" + row.id)
            Text(label).font(AlphaEntryStyle.bodyFont(size: 12)).foregroundStyle(AlphaEntryStyle.secondary)
            DatePicker(label, selection: Binding(
                get: {
                    let range = Self.dateRange(expecting: row.expecting)
                    guard let value = Self.parseDate(child.wrappedValue.date), range.contains(value) else {
                        return Self.defaultDate(expecting: row.expecting)
                    }
                    return value
                },
                set: { value in
                    child.wrappedValue.date = Self.formatDate(value)
                    child.wrappedValue.untouchedDate = false
                }
            ), in: Self.dateRange(expecting: row.expecting), displayedComponents: .date)
            .datePickerStyle(.wheel)
            .labelsHidden()
            .frame(height: 124)
            .clipped()
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(AlphaEntryStyle.outline).allowsHitTesting(false) }
            .accessibilityIdentifier("onboarding-inline-date-" + row.id)
            if row.untouchedDate {
                Button(copy("确认所选日期", "Confirm selected date")) { child.wrappedValue.untouchedDate = false }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("confirm-child-date")
            }
            if row.serverID != nil && !row.isValid {
                Text(copy("请确认有效的出生日期或预产期。", "Confirm a valid date of birth or due date."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var reviewCard: some View {
        let rows = includeChildren ? drafts.filter { !$0.isBlank } : drafts.compactMap { draft in
            guard draft.serverID != nil, let saved = confirmed[draft.id] else { return nil }
            var displayed = draft
            displayed.nickname = saved.nickname
            displayed.date = saved.birthDate
            displayed.gender = saved.gender
            return displayed
        }
        return VStack(spacing: 16) {
            if rows.isEmpty {
                Text(copy("之后可在设置中补充孩子资料。", "You can add children later in Settings."))
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { child in
                card {
                    HStack(spacing: 8) {
                        Text(child.nickname.isEmpty ? copy("孩子资料", "Child profile") : child.nickname)
                            .font(AlphaEntryStyle.bodyFont(size: 18, medium: true))
                            .foregroundStyle(AlphaEntryStyle.secondary)
                        Text(child.expecting ? copy("未出生", "Expecting") : copy("已出生", "Born"))
                            .font(AlphaEntryStyle.bodyFont(size: 12))
                            .foregroundStyle(AlphaEntryStyle.secondary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 28)
                            .background(lavender.opacity(0.18), in: Capsule())
                        Spacer(minLength: 0)
                        if includeChildren && preferences.pending == nil {
                            Button {
                                expecting = child.expecting
                                step = .children
                            } label: {
                                Image("AlphaOnboardingEdit").resizable().scaledToFit()
                                    .frame(width: 20, height: 20)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(copy("编辑", "Edit") + " " + child.nickname)
                        }
                    }
                    reviewLine(copy("性别", "Gender"), childGenderName(child.gender))
                    reviewLine(child.expecting ? copy("预产期", "Due date") : copy("出生日期", "Date of birth"), child.date)
                }
            }
            if preferences.pending != nil && includeChildren {
                Button(copy("稍后补充，继续设置", "Add details later")) { confirmDeferral = true }
                    .frame(minHeight: 44)
            }
        }
        .disabled(saving)
    }

    private func reviewLine(_ label: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(label).font(AlphaEntryStyle.bodyFont(size: 12)).foregroundStyle(AlphaEntryStyle.secondary)
            Spacer()
            Text(value).font(AlphaEntryStyle.bodyFont())
        }
        .frame(minHeight: 44)
    }

    private func childGenderName(_ value: ChildGender) -> String {
        switch value {
        case .boy: return copy("男孩", "Boy")
        case .girl: return copy("女孩", "Girl")
        case .other: return copy("不选择", "Not specified")
        }
    }

    private func issueCard(_ issue: Issue) -> some View {
        card {
            Text(message(issue)).font(.footnote)
            if !loaded {
                Button(copy("重新加载家庭资料", "Retry loading family details")) {
                    operation = Task { await load() }
                }
                .disabled(loading)
            } else if issue == .unconfirmed || issue == .changed {
                let conflict = issue == .changed
                Button(conflict ? copy("使用已保存的资料", "Use saved details")
                       : copy("核对已保存的孩子", "Check saved children")) {
                    start(fallback: .unconfirmed) {
                        try await reconcile(discardConflicts: conflict)
                        if preferences.pending != nil { self.issue = .unconfirmed }
                    }
                }
                .disabled(saving)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 1, green: 250 / 255, blue: 245 / 255).opacity(0.94), in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(AlphaEntryStyle.outline.opacity(2 / 3)))
    }

    private func field(_ title: String, text: Binding<String>, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(AlphaEntryStyle.bodyFont(size: 12)).foregroundStyle(AlphaEntryStyle.secondary)
            TextField("", text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(limit)) }))
                .accessibilityLabel(title)
                .font(.system(size: 16))
                .focused($typing)
                .submitLabel(.done)
                .onSubmit { typing = false }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(AlphaEntryStyle.outline) }
        }
    }

    private func load() async {
        guard !loaded else { return }
        loading = true
        issue = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            async let latest: AlphaUser = api.get("/auth/me", token: token)
            async let children = readChildren()
            let (account, rows) = try await (latest, children)
            try Task.checkCancellation()
            guard account.id == user.id else { throw AlphaAPIError.unauthorized }
            let local = try OnboardingStorage(owner: user.id).read()
            if account.onboardingCompleted == true {
                onCompleted(account)
                return
            }
            preferences = local
            let startingParent = ParentDraft(nickname: account.nickname ?? "", city: account.city ?? "", gender: local.gender)
            parent = startingParent
            originalParent = startingParent
            confirmed = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.payload) })
            drafts = rows.isEmpty ? [.blank(expecting: false)] : rows
            try merge(rows)
            if preferences.pending != nil { issue = .unconfirmed }
            loaded = true
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { issue = .load }
        }
    }

    private func back() {
        guard !saving else { return }
        typing = false
        issue = preferences.pending == nil ? nil : .unconfirmed
        switch step {
        case .parent: onBack()
        case .children: step = .parent
        case .review: step = .children
        }
    }

    private func skip() {
        typing = false
        switch step {
        case .parent:
            committedParent = nil
            parent = originalParent
            step = .children
        case .children:
            confirmDeferral = true
        case .review:
            break
        }
    }

    private func advance() {
        guard loaded && !saving else { return }
        typing = false
        issue = nil
        switch step {
        case .parent:
            let nickname = parent.nickname.trimmed
            guard !nickname.isEmpty else { issue = .parentName; return }
            guard nickname == originalParent.nickname.trimmed || !Self.exceedsChineseNameLimit(nickname) else {
                issue = .parentLimit
                return
            }
            committedParent = parent
            step = .children
        case .children:
            guard preferences.pending == nil else { issue = .unconfirmed; return }
            let rows = drafts.filter { !$0.isBlank }
            guard !rows.isEmpty, rows.allSatisfy({ ($0.isValid && !$0.untouchedDate) || confirmed[$0.id] == $0.payload }) else {
                issue = .incomplete
                return
            }
            includeChildren = true
            step = .review
        case .review:
            start(fallback: .save) { try await finish() }
        }
    }

    private func start(fallback: Issue, work: @escaping () async throws -> Void) {
        guard !saving else { return }
        saving = true
        issue = nil
        operation = Task {
            defer { if !Task.isCancelled { saving = false } }
            do {
                try await work()
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled { onUnauthorized() }
            } catch AlphaAPIError.http(422, "CHINESE_DISPLAY_NAME_TOO_LONG") {
                if !Task.isCancelled { issue = .parentLimit }
            } catch let error as Issue {
                if !Task.isCancelled { issue = error }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { issue = fallback }
            }
        }
    }

    private func finish() async throws {
        try Task.checkCancellation()
        if includeChildren {
            guard preferences.pending == nil else { throw Issue.unconfirmed }
            let entries = drafts.filter { !$0.isBlank }
            guard !entries.isEmpty else { throw Issue.incomplete }
            for child in entries { try await saveChild(child) }
            // Never finish setup if a successful write did not survive a fresh read.
            let persisted = try await readChildren()
            let rows = Dictionary(uniqueKeysWithValues: persisted.map { ($0.id, $0.payload) })
            let ids = drafts.compactMap(\.serverID)
            guard ids.count == entries.count, Set(ids).count == ids.count,
                  Set(ids) == Set(rows.keys),
                  drafts.filter({ !$0.isBlank }).allSatisfy({ draft in
                      guard let id = draft.serverID, let saved = confirmed[draft.id] else { return false }
                      return rows[id] == saved && draft.payload.preservingDetails(from: saved) == saved
                  }) else { throw Issue.changed }
        }
        let nickname = committedParent?.nickname.trimmed
        let city = committedParent?.city.trimmed
        if let gender = committedParent?.gender, preferences.gender != gender {
            var updated = preferences
            updated.gender = gender
            try saveLocal(updated)
        }
        let request = ProfileUpdate(
            nickname: nickname == originalParent.nickname.trimmed ? nil : nickname,
            city: city == originalParent.city.trimmed ? nil : city
        )
        try Task.checkCancellation()
        let updated: AlphaUser = try await api.send("/auth/me", method: "PUT", token: token, body: request)
        try Task.checkCancellation()
        guard updated.id == user.id, updated.onboardingCompleted == true else { throw Issue.save }
        onCompleted(updated)
    }

    private func saveChild(_ child: ChildDraft) async throws {
        try Task.checkCancellation()
        let payload = child.payload
        if confirmed[child.id] == payload { return }
        guard child.isValid else { throw Issue.incomplete }
        let visible = try await readChildren()
        try Task.checkCancellation()
        if let id = child.serverID {
            guard let server = visible.first(where: { $0.serverID == id }) else { throw Issue.changed }
            // Retain private fields managed elsewhere even if changed since load.
            let update = payload.preservingDetails(from: server.payload)
            if server.payload == update {
                remember(child.id, server: server)
                return
            }
            guard let baseline = confirmed[child.id],
                  baseline.preservingDetails(from: server.payload) == server.payload else { throw Issue.changed }
            let record: CloudChild = try await api.send(try childPath(id), method: "PUT", token: token, body: update)
            try Task.checkCancellation()
            _ = try CloudChild.checked([record], owner: user.id)
            let saved = ChildDraft(record)
            guard saved.serverID == id, saved.payload == update else { throw Issue.unconfirmed }
            remember(child.id, server: saved)
            return
        }
        guard preferences.pending == nil else { throw Issue.unconfirmed }
        // Store the request marker before POST. A crash, timeout, or lost
        // response cannot turn this into a second create on retry.
        var updated = preferences
        updated.pending = PendingChild(
            draftID: child.id, fingerprint: try payload.fingerprint(),
            previousIDs: Set(visible.compactMap { $0.serverID })
        )
        try saveLocal(updated)
        do {
            let record: CloudChild = try await api.send("/children", token: token, body: payload)
            try Task.checkCancellation()
            _ = try CloudChild.checked([record], owner: user.id)
            let saved = ChildDraft(record)
            guard let id = saved.serverID, updated.pending?.previousIDs.contains(id) == false,
                  saved.payload == payload else { throw Issue.unconfirmed }
            try confirmCreate(draftID: child.id, server: saved)
        } catch is CancellationError {
            throw CancellationError()
        } catch AlphaAPIError.unauthorized {
            try clearPending()
            throw AlphaAPIError.unauthorized
        } catch let error as AlphaAPIError {
            switch error {
            case .invalidRequest, .http(400, _), .http(403, _), .http(404, _), .http(422, _):
                try clearPending()
                throw error
            default:
                try await verifyCreate()
            }
        } catch {
            try await verifyCreate()
        }
    }

    private func deleteSaved(_ child: ChildDraft) async throws {
        guard let id = child.serverID, preferences.pending == nil else { throw Issue.unconfirmed }
        do {
            let _: DeleteResult = try await api.send(try childPath(id), method: "DELETE", token: token, body: EmptyBody())
        } catch AlphaAPIError.unauthorized {
            throw AlphaAPIError.unauthorized
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A lost DELETE response is checked by this exact server ID below.
        }
        let rows = try await readChildren()
        try Task.checkCancellation()
        guard !rows.contains(where: { $0.serverID == id }) else { throw Issue.delete }
        drafts.removeAll { $0.serverID == id }
        confirmed.removeValue(forKey: child.id)
    }

    private func readChildren() async throws -> [ChildDraft] {
        let rows: [CloudChild] = try await api.get("/children", token: token)
        try Task.checkCancellation()
        return try CloudChild.checked(rows, owner: user.id).map(ChildDraft.init)
    }

    private func verifyCreate() async throws {
        do {
            try await reconcile()
            guard preferences.pending == nil else { throw Issue.unconfirmed }
        } catch AlphaAPIError.unauthorized {
            throw AlphaAPIError.unauthorized
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Issue.unconfirmed
        }
    }

    private func reconcile(discardConflicts: Bool = false) async throws {
        let visible = try await readChildren()
        try Task.checkCancellation()
        try merge(visible, discardConflicts: discardConflicts)
    }

    private func merge(_ visible: [ChildDraft], discardConflicts: Bool = false) throws {
        if let pending = preferences.pending {
            let matches = try visible.filter { row in
                guard let id = row.serverID, !pending.previousIDs.contains(id) else { return false }
                return try row.payload.fingerprint() == pending.fingerprint
            }
            if matches.count == 1, let match = matches.first {
                try confirmCreate(draftID: pending.draftID, server: match)
            }
        }
        if discardConflicts {
            let serverIDs = Set(visible.compactMap { $0.serverID })
            let removed = drafts.filter { $0.serverID.map { !serverIDs.contains($0) } ?? false }
            for row in removed { confirmed.removeValue(forKey: row.id) }
            drafts.removeAll { $0.serverID.map { !serverIDs.contains($0) } ?? false }
        }
        for row in visible {
            if let index = drafts.firstIndex(where: { $0.serverID == row.serverID }) {
                let draft = drafts[index]
                let baseline = confirmed[draft.id]
                let changed = baseline?.preservingDetails(from: row.payload) != row.payload
                if baseline == draft.payload || (discardConflicts && changed) {
                    remember(draft.id, server: row)
                }
            } else {
                drafts.append(row)
                confirmed[row.id] = row.payload
            }
        }
    }

    private func confirmCreate(draftID: String, server: ChildDraft) throws {
        if drafts.contains(where: { $0.id == draftID }) {
            remember(draftID, server: server)
        }
        try clearPending()
    }

    private func remember(_ draftID: String, server: ChildDraft) {
        confirmed[draftID] = server.payload
        if let index = drafts.firstIndex(where: { $0.id == draftID }) {
            var updated = server
            updated.id = draftID
            drafts[index] = updated
        }
    }

    private func clearPending() throws {
        var updated = preferences
        updated.pending = nil
        try saveLocal(updated)
    }

    private func saveLocal(_ updated: SavedState) throws {
        try Task.checkCancellation()
        try OnboardingStorage(owner: user.id).save(updated)
        preferences = updated
    }

    private func childPath(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw AlphaAPIError.invalidRequest }
        return "/children/\(id)"
    }

    private func copy(_ cn: String, _ en: String) -> String { chinese ? cn : en }

    private func message(_ issue: Issue) -> String {
        switch issue {
        case .load: return copy("家庭资料加载失败，请重试。", "Family details could not be loaded. Please retry.")
        case .save: return copy("资料尚未完整保存，请重试。", "Setup was not fully saved. Please retry.")
        case .unconfirmed:
            return copy("孩子资料的保存结果尚未确认。请核对已保存的资料，或选择稍后补充。",
                        "A child's save has not been confirmed. Check saved profiles or add details later.")
        case .changed:
            return copy("这份孩子资料在另一处有改动。请核对已保存的资料后重新编辑。",
                        "This profile was changed elsewhere. Check the saved details before editing it again.")
        case .parentName: return copy("请填写称呼，或跳过此步骤。", "Enter your name, or skip this step.")
        case .parentLimit: return copy("含中文的称呼最多 8 个字。", "Names containing Chinese characters can have up to 8 characters.")
        case .incomplete: return copy("请填写孩子昵称并确认日期，或点右上角跳过。", "Enter a nickname and confirm a date, or tap Skip.")
        case .delete: return copy("删除结果尚未确认，资料仍保留在这里。", "Deletion is unconfirmed. The profile is still shown here.")
        }
    }

    nonisolated static var calendar: Calendar { Calendar(identifier: .gregorian) }
    nonisolated static var today: Date { calendar.startOfDay(for: Date()) }

    nonisolated static func defaultDate(expecting: Bool) -> Date {
        expecting ? calendar.date(byAdding: .day, value: 1, to: today)! : today
    }

    nonisolated static func dateRange(expecting: Bool) -> ClosedRange<Date> {
        expecting
            ? defaultDate(expecting: true)...calendar.date(byAdding: .day, value: 280, to: today)!
            : calendar.date(from: DateComponents(year: 1, month: 1, day: 1))!...today
    }

    nonisolated static func formatDate(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1, parts.month ?? 1, parts.day ?? 1)
    }

    nonisolated static func parseDate(_ value: String) -> Date? {
        let fields = value.split(separator: "-")
        guard fields.count == 3, let year = Int(fields[0]), let month = Int(fields[1]), let day = Int(fields[2]),
              year > 0, let result = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              formatDate(result) == value else { return nil }
        return result
    }

    private static func exceedsChineseNameLimit(_ name: String) -> Bool {
        name.unicodeScalars.count > 8 && name.range(of: "\\p{Han}", options: .regularExpression) != nil
    }

    enum ParentGender: String, Codable { case female, male, hidden }

    // This optional answer is device-only, never a substitute for parent_role.
    static func localGender(owner: String) throws -> ParentGender {
        try OnboardingStorage(owner: owner).read().gender
    }
    static func changeLocalGender(_ value: ParentGender, owner: String) throws {
        let storage = OnboardingStorage(owner: owner)
        var state = try storage.read()
        state.gender = value
        try storage.save(state)
        guard try storage.read().gender == value else { throw Issue.save }
    }
    enum ChildGender: String, Codable { case boy, girl, other }

    private struct ParentDraft {
        var nickname = ""
        var city = ""
        var gender = ParentGender.hidden
    }

    struct CloudChild: Decodable, Identifiable, Equatable {
        let userID: String?
        var payload: ChildPayload {
            ChildPayload(nickname: nickname ?? "", birthDate: birthDate ?? "",
                         gender: ChildGender(rawValue: gender ?? "") ?? .other,
                         allergies: allergies ?? [], notes: notes ?? "")
        }
        static func checked(_ records: [Self], owner: String) throws -> [Self] {
            guard !owner.isEmpty, Set(records.map(\.id)).count == records.count,
                  records.allSatisfy({ !$0.id.isEmpty && ($0.userID == nil || $0.userID == owner) })
            else { throw AlphaAPIError.invalidResponse }
            return records
        }

        let id: String
        let nickname: String?
        let birthDate: String?
        let gender: String?
        let allergies: [String]?
        let notes: String?

        enum CodingKeys: String, CodingKey {
            case userID = "user_id"
            case id, nickname, gender, allergies, notes
            case birthDate = "birth_date"
        }
    }

    struct ChildPayload: Encodable, Equatable {
        let nickname: String
        let birthDate: String
        let gender: ChildGender
        let allergies: [String]
        let notes: String

        enum CodingKeys: String, CodingKey {
            case nickname, gender, allergies, notes
            case birthDate = "birth_date"
        }

        func fingerprint() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        }

        func preservingDetails(from other: ChildPayload) -> ChildPayload {
            ChildPayload(nickname: nickname, birthDate: birthDate, gender: gender, allergies: other.allergies, notes: other.notes)
        }
    }

    private struct ChildDraft: Identifiable {
        var id: String
        let serverID: String?
        var nickname: String
        var date: String
        let expecting: Bool
        var gender: ChildGender
        let allergies: [String]
        let notes: String
        var untouchedDate = false

        var payload: ChildPayload {
            ChildPayload(nickname: nickname.trimmed, birthDate: date, gender: gender, allergies: allergies, notes: notes)
        }

        var isBlank: Bool {
            serverID == nil && nickname.trimmed.isEmpty && untouchedDate && gender == .other
        }

        var isValid: Bool {
            guard !nickname.trimmed.isEmpty, let value = AlphaOnboarding.parseDate(date) else { return false }
            return AlphaOnboarding.dateRange(expecting: expecting).contains(value)
        }

        private init(expecting: Bool) {
            id = UUID().uuidString
            serverID = nil
            nickname = ""
            date = AlphaOnboarding.formatDate(AlphaOnboarding.defaultDate(expecting: expecting))
            self.expecting = expecting
            gender = .other
            allergies = []
            notes = ""
            untouchedDate = true
        }

        init(_ cloud: CloudChild) {
            id = cloud.id
            serverID = cloud.id
            nickname = cloud.nickname ?? ""
            date = cloud.birthDate ?? ""
            expecting = AlphaOnboarding.parseDate(date).map { $0 > AlphaOnboarding.today } ?? false
            gender = ChildGender(rawValue: cloud.gender ?? "") ?? .other
            allergies = cloud.allergies ?? []
            notes = cloud.notes ?? ""
        }

        static func blank(expecting: Bool) -> ChildDraft { ChildDraft(expecting: expecting) }
    }

    private struct PendingChild: Codable {
        let draftID: String
        let fingerprint: String
        let previousIDs: Set<String>
    }

    private struct SavedState: Codable {
        var gender = ParentGender.hidden
        var pending: PendingChild?
    }

    private struct OnboardingStorage {
        let owner: String
        private var key: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "\(AlphaUpdateCheck.bundleID).onboarding.v1",
                kSecAttrAccount as String: owner,
            ]
        }

        func read() throws -> SavedState {
            var query = key
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return SavedState() }
            guard status == errSecSuccess, let data = result as? Data else { throw Issue.load }
            return try JSONDecoder().decode(SavedState.self, from: data)
        }

        func save(_ state: SavedState) throws {
            let data = try JSONEncoder().encode(state)
            var status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var item = key
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw Issue.save }
        }
    }

    private struct ProfileUpdate: Encodable {
        let nickname: String?
        let city: String?
        let onboardingCompleted = true

        enum CodingKeys: String, CodingKey {
            case nickname, city
            case onboardingCompleted = "onboarding_completed"
        }
    }

    private struct EmptyBody: Encodable {}
    private struct DeleteResult: Decodable { let ok: Bool }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
