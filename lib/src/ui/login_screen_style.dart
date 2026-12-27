import 'package:flutter/material.dart';

/// Optional styling for [LoginScreen]. All fields are optional; defaults come from theme.
class LoginScreenStyle {
  final TextStyle? titleStyle;
  final double? iconSize;
  final Color? iconColor;
  final InputDecoration? baseUrlDecoration;
  final InputDecoration? usernameDecoration;
  final InputDecoration? passwordDecoration;
  final InputDecoration? mobileDecoration;
  final InputDecoration? otpDecoration;
  final ButtonStyle? loginButtonStyle;
  final ButtonStyle? mobileButtonStyle;
  final ButtonStyle? oauthButtonStyle;
  final ButtonStyle? socialButtonStyle;
  final TextStyle? orDividerTextStyle;
  final EdgeInsets? padding;
  final Color? errorBackgroundColor;
  final TextStyle? errorTextStyle;

  /// Title of the app bar. When null, "Frappe Login".
  final String? title;

  /// Set to false to leave out the app bar, for a full-page sign-in.
  final bool showAppBar;

  /// Shown above the fields in place of the default icon and heading, such as
  /// the app's logo and name.
  final Widget? header;

  /// Shown below every sign-in method.
  final Widget? footer;

  /// Text of the password sign-in button. When null, "Login".
  final String? loginLabel;

  const LoginScreenStyle({
    this.titleStyle,
    this.iconSize,
    this.iconColor,
    this.baseUrlDecoration,
    this.usernameDecoration,
    this.passwordDecoration,
    this.mobileDecoration,
    this.otpDecoration,
    this.loginButtonStyle,
    this.mobileButtonStyle,
    this.oauthButtonStyle,
    this.socialButtonStyle,
    this.orDividerTextStyle,
    this.padding,
    this.errorBackgroundColor,
    this.errorTextStyle,
    this.title,
    this.showAppBar = true,
    this.header,
    this.footer,
    this.loginLabel,
  });
}
