import 'package:flutter/material.dart';

/// Client-side mirror of the backend password policy
/// (`validatePasswordPolicy` in metroflow-backend server/services/auth.ts):
///   - minimum 8 characters
///   - at least one letter AND one digit
///   - not on the common-password denylist
/// Surfaced as a live checklist under the password fields so customers learn
/// the rules while typing instead of failing submit.
const Set<String> kCommonPasswords = {
  '12345678', '123456789', '1234567890', 'password', 'password1', 'password12',
  'password123', 'passw0rd', 'qwerty123', 'qwertyui', '11111111', '00000000',
  '12121212', '12341234', '12345678a', 'abcd1234', 'abcd12345', 'iloveyou1',
  'metricorex', 'metricorex1', 'admin1234', 'letmein12', 'welcome1', 'welcome12',
};

/// First failing rule as a human sentence — mirrors the backend errors.
/// Returns null when the password satisfies the policy.
String? validatePasswordPolicy(String? password) {
  final value = password ?? '';
  if (value.length < 8) {
    return 'Password must be at least 8 characters long';
  }
  final hasLetter = RegExp(r'[a-zA-Z]').hasMatch(value);
  final hasDigit = RegExp(r'[0-9]').hasMatch(value);
  if (!hasLetter || !hasDigit) {
    return 'Password must contain at least one letter and one number';
  }
  if (kCommonPasswords.contains(value.toLowerCase())) {
    return 'This password is too common. Please choose a stronger one';
  }
  return null;
}

/// Live checklist rendered under the "New password" field while typing.
class PasswordPolicyChecklist extends StatelessWidget {
  final String password;
  const PasswordPolicyChecklist({super.key, required this.password});

  @override
  Widget build(BuildContext context) {
    if (password.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final okColor = Colors.green.shade600;
    final pendingColor = theme.colorScheme.onSurfaceVariant;
    final rules = <List<dynamic>>[
      <dynamic>[password.length >= 8, 'At least 8 characters'],
      <dynamic>[
        RegExp(r'[a-zA-Z]').hasMatch(password) &&
            RegExp(r'[0-9]').hasMatch(password),
        'Contains letters and numbers',
      ],
      <dynamic>[
        !kCommonPasswords.contains(password.toLowerCase()),
        'Not a common password',
      ],
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final rule in rules)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Icon(
                    rule[0] == true
                        ? Icons.check_circle_rounded
                        : Icons.radio_button_unchecked,
                    size: 14,
                    color: rule[0] == true ? okColor : pendingColor,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    rule[1] as String,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: rule[0] == true ? okColor : pendingColor,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
